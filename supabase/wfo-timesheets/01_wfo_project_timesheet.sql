-- WFO timesheets / 01 -- Project timesheets on the canonical employee record. NOT APPLIED.
-- Prerequisite: admin.privilege must contain 'APPROVE' (see 00_prerequisite_approve_privilege.sql).
-- Rollback: rollbacks/ROLLBACK.sql. Recovery: the file is one transaction; a failure changes nothing.
--
-- Live audit (read-only, 2026-10-01) that shaped this file:
--   * wfo.wfo_timesheet already keys on employee_id -> wfo_employee(organization_id, employee_id). There is NO
--     person_id column anywhere in wfo/admin/public, so there is no legacy mapping to perform. 0 rows.
--   * wfo_employee_project has only its primary key: NO unique key on (employee, project) and no overlap rule.
--     Entries therefore point at the PROJECT and the guard checks that a non-cancelled assignment covers the date.
--   * The existing wfo_timesheet policies and the existing grants refer to interface WFO_TIMESHEETS, which does not
--     exist, so they authorize nobody today. They are replaced; writes become function-only.
--   * wfo_timesheet.decision_note is renamed rejection_reason (no data, no dependants).
--
-- Contract: writes only through the five functions below (SECURITY DEFINER, organization from
-- admin.fn_caller_organization_id(), employee from auth.uid() via wfo.fn_current_employee_id()). The triggers
-- enforce the same rules at table level, so a stray grant or a service-role script cannot bypass them.
begin;

do $$
declare v_app bigint; v_mod bigint; v_n int; v_row admin.application_interface;
begin
  if to_regclass('wfo.wfo_timesheet_entry') is not null then
    raise exception 'wfo_timesheet_entry already exists: this file is already applied. Nothing changed.';
  end if;
  if to_regclass('wfo.wfo_timesheet') is null or to_regclass('wfo.wfo_employee') is null
     or to_regclass('wfo.wfo_project') is null or to_regclass('wfo.wfo_employee_project') is null then
    raise exception 'A required wfo table is missing. Nothing changed.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_timesheet' and column_name = 'person_id') then
    raise exception 'wfo_timesheet.person_id exists: a legacy person-to-employee mapping must be reviewed first. Nothing changed.';
  end if;
  if not exists (select 1 from admin.privilege where privilege_code = 'APPROVE') then
    raise exception 'admin.privilege has no APPROVE code. Apply 00_prerequisite_approve_privilege.sql (decision required) first. Nothing changed.';
  end if;
  -- Existing rows must satisfy the new constraints; this file never rewrites or deletes them.
  if exists (select 1 from wfo.wfo_timesheet where extract(isodow from week_start) <> 1) then
    raise exception 'Existing timesheets have a week_start that is not a Monday. Nothing changed.';
  end if;
  if exists (select 1 from wfo.wfo_timesheet group by organization_id, employee_id, week_start having count(*) > 1) then
    raise exception 'Existing timesheets are duplicated per employee and week. Nothing changed.';
  end if;
  if exists (select 1 from wfo.wfo_timesheet where (status <> 'draft' and submitted_at is null)
                or (status in ('approved','rejected') and decided_at is null)
                or (status = 'rejected' and btrim(coalesce(decision_note, '')) = '')) then
    raise exception 'Existing timesheets lack the submission/decision data the new constraints require. Nothing changed.';
  end if;

  select application_id into v_app from admin.application where application_code = 'WFO';
  if v_app is null then raise exception 'WFO application not found. Nothing changed.'; end if;
  select count(*), min(module_id) into v_n, v_mod from admin.application_module where application_id = v_app and module_code = 'WFO_SELF';
  if v_n <> 1 then raise exception 'Expected exactly one WFO_SELF module, found %. Nothing changed.', v_n; end if;
  -- Reuse, never create: the Team, HR and Report rows must already be there exactly once.
  if (select count(*) from admin.application_interface where application_id = v_app
        and interface_code in ('WFO_TEAM_TIMESHEET','WFO_HR_TIMESHEET','WFO_RPT_TIMESHEET')) <> 3 then
    raise exception 'WFO_TEAM_TIMESHEET / WFO_HR_TIMESHEET / WFO_RPT_TIMESHEET must each exist exactly once. Nothing changed.';
  end if;
  select count(*) into v_n from admin.application_interface where application_id = v_app and interface_code = 'WFO_MY_TIMESHEET';
  if v_n > 1 then raise exception 'Found % WFO_MY_TIMESHEET rows. Nothing changed.', v_n; end if;
  if exists (select 1 from admin.application_interface where application_id = v_app and route = '/wfo/me/timesheets' and interface_code <> 'WFO_MY_TIMESHEET') then
    raise exception 'Route /wfo/me/timesheets is used by another interface. Nothing changed.';
  end if;
  if v_n = 1 then
    select * into v_row from admin.application_interface where application_id = v_app and interface_code = 'WFO_MY_TIMESHEET';
    if v_row.module_id <> v_mod or v_row.interface_type is distinct from 'PAGE' or v_row.route is distinct from '/wfo/me/timesheets'
       or coalesce(v_row.component_key, '') not in ('wfo.my-timesheet', 'wfo.coming-soon')
       or v_row.parent_interface_id is not null or not v_row.is_navigable or not v_row.status then
      raise exception 'WFO_MY_TIMESHEET exists (interface_id %) with incompatible metadata. Nothing changed.', v_row.interface_id;
    end if;
  end if;
end $$;

-- ---------------------------------------------------------------- weekly header: extend, preserve ids and data
alter table wfo.wfo_timesheet rename column decision_note to rejection_reason;
alter table wfo.wfo_timesheet
  add column submitted_by bigint references admin.app_user(user_id) on delete restrict,
  add column decided_by bigint references admin.app_user(user_id) on delete restrict,
  add column revision_number integer not null default 1 check (revision_number >= 1),
  add constraint wfo_timesheet_week_is_monday check (extract(isodow from week_start) = 1),
  add constraint wfo_timesheet_employee_week_key unique (organization_id, employee_id, week_start),
  -- Target for composite foreign keys: a child row must carry the SAME organization and employee as its timesheet.
  add constraint wfo_timesheet_org_ts_emp_key unique (organization_id, timesheet_id, employee_id),
  add constraint wfo_timesheet_state_data check (
    (status = 'draft' or submitted_at is not null)
    and (status not in ('approved','rejected') or decided_at is not null)
    and (status <> 'rejected' or btrim(coalesce(rejection_reason, '')) <> ''));

-- ---------------------------------------------------------------- daily entries
create table wfo.wfo_timesheet_entry (
  entry_id uuid primary key default gen_random_uuid(),
  timesheet_id uuid not null,
  organization_id bigint not null,
  employee_id uuid not null,
  project_id uuid not null,
  work_date date not null,
  hours numeric(4,2) not null check (hours > 0 and hours <= 24),
  description text check (description is null or btrim(description) <> ''),
  is_billable boolean not null default true,
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  foreign key (organization_id, timesheet_id, employee_id)
    references wfo.wfo_timesheet(organization_id, timesheet_id, employee_id) on delete cascade,
  foreign key (organization_id, project_id) references wfo.wfo_project(organization_id, project_id) on delete restrict,
  -- One entry per project per day for an employee. The week-uniqueness of the timesheet makes this per-timesheet too.
  unique (organization_id, employee_id, project_id, work_date)
);
create index wfo_timesheet_entry_timesheet_idx on wfo.wfo_timesheet_entry (timesheet_id);

-- ---------------------------------------------------------------- immutable transition history
create table wfo.wfo_timesheet_history (
  history_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  timesheet_id uuid not null,
  employee_id uuid not null,
  event_type text not null check (event_type in ('created','submitted','approved','rejected','reopened')),
  from_status text,
  to_status text not null,
  total_hours numeric not null,
  revision_number integer not null,
  reason text,
  actor_user_id bigint references admin.app_user(user_id) on delete restrict,
  actor_auth_user_id uuid,
  occurred_at timestamptz not null default now(),
  foreign key (organization_id, timesheet_id, employee_id)
    references wfo.wfo_timesheet(organization_id, timesheet_id, employee_id) on delete cascade
);
create index wfo_timesheet_history_timesheet_idx on wfo.wfo_timesheet_history (timesheet_id, occurred_at);

-- ---------------------------------------------------------------- triggers
-- State machine, server-owned columns and the lock. Allowed moves: draft->submitted, submitted->approved,
-- submitted->rejected, rejected->draft (reopen; revision +1). Submitted and approved rows are frozen.
create or replace function wfo.fn_wfo_timesheet_guard()
returns trigger language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then raise exception 'Timesheets are created as draft.' using errcode = '23514'; end if;
    new.total_hours := 0; new.revision_number := 1;
    new.submitted_at := null; new.submitted_by := null; new.decided_at := null; new.decided_by := null; new.rejection_reason := null;
    return new;
  end if;
  if new.week_start is distinct from old.week_start then raise exception 'wfo_timesheet.week_start is immutable.' using errcode = '23514'; end if;

  -- The weekly total is never client-supplied. Frozen rows keep theirs (legacy rows may carry hours without entries).
  if old.status in ('submitted','approved') then new.total_hours := old.total_hours;
  else select coalesce(sum(hours), 0) into new.total_hours from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id;
  end if;

  if new.status = old.status then
    if old.status in ('submitted','approved') then
      if new.note is distinct from old.note or new.submitted_at is distinct from old.submitted_at or new.submitted_by is distinct from old.submitted_by
         or new.decided_at is distinct from old.decided_at or new.decided_by is distinct from old.decided_by
         or new.rejection_reason is distinct from old.rejection_reason or new.revision_number is distinct from old.revision_number then
        raise exception 'A % timesheet is locked.', old.status using errcode = '55000';
      end if;
    else  -- draft / rejected: only the note and the computed total may move
      new.submitted_at := old.submitted_at; new.submitted_by := old.submitted_by; new.decided_at := old.decided_at;
      new.decided_by := old.decided_by; new.rejection_reason := old.rejection_reason; new.revision_number := old.revision_number;
    end if;
    return new;
  end if;

  if (old.status, new.status) not in (('draft','submitted'), ('submitted','approved'), ('submitted','rejected'), ('rejected','draft')) then
    raise exception 'Invalid timesheet status change % -> %.', old.status, new.status using errcode = '23514';
  end if;
  new.revision_number := old.revision_number; new.submitted_at := old.submitted_at; new.submitted_by := old.submitted_by;
  new.decided_at := old.decided_at; new.decided_by := old.decided_by;
  if new.status = 'submitted' then
    if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id) then
      raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
    end if;
    new.submitted_at := now(); new.submitted_by := admin.fn_caller_user_id();
    new.decided_at := null; new.decided_by := null; new.rejection_reason := null;
  elsif new.status in ('approved','rejected') then
    if auth.uid() is not null and exists (select 1 from wfo.wfo_employee e where e.employee_id = new.employee_id and e.auth_user_id = auth.uid()) then
      raise exception 'You cannot review your own timesheet.' using errcode = '42501';
    end if;
    if new.status = 'rejected' then
      new.rejection_reason := nullif(btrim(coalesce(new.rejection_reason, '')), '');
      if new.rejection_reason is null then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
    else new.rejection_reason := null; end if;
    new.decided_at := now(); new.decided_by := admin.fn_caller_user_id();
  else  -- rejected -> draft
    new.revision_number := old.revision_number + 1;
  end if;
  return new;
end $$;
create trigger trg_wfo_timesheet_guard before insert or update on wfo.wfo_timesheet
  for each row execute function wfo.fn_wfo_timesheet_guard();   -- sorts before the existing trg_wfo_timesheet_stamp_audit

create or replace function wfo.fn_wfo_timesheet_record_history()
returns trigger language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare v_event text;
begin
  if tg_op = 'INSERT' then v_event := 'created';
  elsif new.status is distinct from old.status then
    v_event := case new.status when 'submitted' then 'submitted' when 'approved' then 'approved' when 'rejected' then 'rejected' else 'reopened' end;
  else return null; end if;
  insert into wfo.wfo_timesheet_history (organization_id, timesheet_id, employee_id, event_type, from_status, to_status,
    total_hours, revision_number, reason, actor_user_id, actor_auth_user_id)
  values (new.organization_id, new.timesheet_id, new.employee_id, v_event, case when tg_op = 'UPDATE' then old.status end, new.status,
    new.total_hours, new.revision_number, case when new.status = 'rejected' then new.rejection_reason end,
    admin.fn_caller_user_id(), auth.uid());
  return null;
end $$;
create trigger trg_wfo_timesheet_record_history after insert or update on wfo.wfo_timesheet
  for each row execute function wfo.fn_wfo_timesheet_record_history();

-- A DELETE that arrives through a foreign-key cascade (pg_trigger_depth() > 1) is allowed so that
-- admin.fn_delete_organization_cascade, which deletes wfo_timesheet, still works. A direct DELETE is not.
create or replace function wfo.fn_wfo_timesheet_history_immutable()
returns trigger language plpgsql set search_path = wfo, pg_temp as $$
begin
  if tg_op = 'DELETE' and pg_trigger_depth() > 1 then return old; end if;
  raise exception 'Timesheet history is immutable.' using errcode = '55000';
end $$;
create trigger trg_wfo_timesheet_history_immutable before update or delete on wfo.wfo_timesheet_history
  for each row execute function wfo.fn_wfo_timesheet_history_immutable();
create trigger trg_wfo_timesheet_history_no_truncate before truncate on wfo.wfo_timesheet_history
  for each statement execute function wfo.fn_wfo_timesheet_history_immutable();

create or replace function wfo.fn_wfo_timesheet_entry_guard()
returns trigger language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare v_ts wfo.wfo_timesheet; v_key uuid; v_day numeric;
begin
  if tg_op = 'DELETE' then
    if pg_trigger_depth() > 1 then return old; end if;   -- cascade from a timesheet delete
    v_key := old.timesheet_id;
  else v_key := new.timesheet_id; end if;
  -- Lock the parent: serializes concurrent edits so the 24h-per-day check cannot be raced.
  select * into v_ts from wfo.wfo_timesheet where timesheet_id = v_key for update;
  if not found then raise exception 'Timesheet not found.' using errcode = 'P0002'; end if;
  if v_ts.status not in ('draft','rejected') then raise exception 'A % timesheet is locked.', v_ts.status using errcode = '55000'; end if;
  if tg_op = 'DELETE' then return old; end if;

  if new.organization_id <> v_ts.organization_id or new.employee_id <> v_ts.employee_id then
    raise exception 'An entry must belong to the organization and employee of its timesheet.' using errcode = '23514';
  end if;
  if new.work_date < v_ts.week_start or new.work_date > v_ts.week_start + 6 then
    raise exception 'Work date % is outside the week starting %.', new.work_date, v_ts.week_start using errcode = '23514';
  end if;
  if not exists (select 1 from wfo.wfo_employee_project ep
                  where ep.organization_id = new.organization_id and ep.employee_id = new.employee_id and ep.project_id = new.project_id
                    and ep.status <> 'cancelled' and ep.start_date <= new.work_date and (ep.end_date is null or ep.end_date >= new.work_date)) then
    raise exception 'The employee is not assigned to this project on %.', new.work_date using errcode = '23514';
  end if;
  -- Only a cancelled project is refused. Planned work and historical entries against completed projects are valid,
  -- so the project's status is deliberately not required to be 'active'.
  if exists (select 1 from wfo.wfo_project pr where pr.organization_id = new.organization_id and pr.project_id = new.project_id and pr.status = 'cancelled') then
    raise exception 'The project is cancelled; time cannot be entered against it.' using errcode = '23514';
  end if;
  select coalesce(sum(hours), 0) into v_day from wfo.wfo_timesheet_entry
   where organization_id = new.organization_id and employee_id = new.employee_id and work_date = new.work_date and entry_id <> new.entry_id;
  if v_day + new.hours > 24 then
    raise exception 'Hours on % would exceed 24 for the day.', new.work_date using errcode = '23514';
  end if;
  return new;
end $$;
create trigger trg_wfo_timesheet_entry_guard before insert or update or delete on wfo.wfo_timesheet_entry
  for each row execute function wfo.fn_wfo_timesheet_entry_guard();
create trigger trg_wfo_timesheet_entry_stamp_audit before insert or update on wfo.wfo_timesheet_entry
  for each row execute function wfo.fn_wfo_operations_stamp_audit('entry_id','timesheet_id','employee_id');

-- Touch the header so its guard recomputes total_hours. Row-level is fine at <= ~35 entries per week.
create or replace function wfo.fn_wfo_timesheet_entry_total()
returns trigger language plpgsql security definer set search_path = wfo, pg_temp as $$
begin
  if tg_op = 'DELETE' then
    if pg_trigger_depth() > 1 then return null; end if;
    update wfo.wfo_timesheet set total_hours = total_hours where timesheet_id = old.timesheet_id;
  else update wfo.wfo_timesheet set total_hours = total_hours where timesheet_id = new.timesheet_id; end if;
  return null;
end $$;
create trigger trg_wfo_timesheet_entry_total after insert or update or delete on wfo.wfo_timesheet_entry
  for each row execute function wfo.fn_wfo_timesheet_entry_total();

-- ---------------------------------------------------------------- RLS and grants (clients read; functions write)
drop policy wfo_timesheet_select on wfo.wfo_timesheet;
drop policy wfo_timesheet_insert on wfo.wfo_timesheet;
drop policy wfo_timesheet_update on wfo.wfo_timesheet;
drop policy wfo_timesheet_delete on wfo.wfo_timesheet;
revoke insert, update, delete, truncate on wfo.wfo_timesheet from authenticated, anon;

do $$
declare t text;
begin
  foreach t in array array['wfo_timesheet_entry','wfo_timesheet_history'] loop
    execute format('revoke all on wfo.%I from public, anon, authenticated', t);
    execute format('grant select on wfo.%I to authenticated', t);
    execute format('grant all on wfo.%I to service_role', t);
    execute format('alter table wfo.%I enable row level security', t);
    execute format($p$create policy active_organization_only on wfo.%I as restrictive for all to authenticated
      using (organization_id = (select admin.fn_caller_organization_id()))
      with check (organization_id = (select admin.fn_caller_organization_id()))$p$, t);
    execute format($p$create policy must_change_password_guard on wfo.%I as restrictive for all to authenticated
      using ((select admin.fn_session_must_change_password()) is not true)
      with check ((select admin.fn_session_must_change_password()) is not true)$p$, t);
  end loop;
  -- Three read paths on all three tables. Managers read through fn_team_timesheets, not the tables.
  --   self: an employee reads their own rows, drafts included.
  --   hr:   WFO_HR_TIMESHEET READ reads every status (drafts too) in the active organization.
  --   rpt:  WFO_RPT_TIMESHEET READ reads submitted/approved/rejected only: never an editable draft or its entries.
  foreach t in array array['wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history'] loop
    execute format($p$create policy %I on wfo.%I for select to authenticated
      using (employee_id = wfo.fn_current_employee_id()
             and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_TIMESHEET'], 'READ'))$p$, t || '_self_select', t);
    execute format($p$create policy %I on wfo.%I for select to authenticated
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_TIMESHEET'], 'READ'))$p$, t || '_hr_select', t);
  end loop;
  create policy wfo_timesheet_rpt_select on wfo.wfo_timesheet for select to authenticated
    using (status <> 'draft' and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RPT_TIMESHEET'], 'READ'));
  foreach t in array array['wfo_timesheet_entry','wfo_timesheet_history'] loop
    execute format($p$create policy %I on wfo.%I for select to authenticated
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RPT_TIMESHEET'], 'READ')
             and exists (select 1 from wfo.wfo_timesheet ts where ts.timesheet_id = %I.timesheet_id and ts.status <> 'draft'))$p$, t || '_rpt_select', t, t);
  end loop;
end $$;
-- fn_team_timesheets never lists drafts, for managers and for HR alike.

-- ---------------------------------------------------------------- functions
create or replace function wfo.fn_my_timesheet(p_week_start date)
returns jsonb language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'READ') then
    raise exception 'Not authorized to view timesheets.' using errcode = '42501';
  end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start;
  return jsonb_build_object(
    'week_start', p_week_start,
    'timesheet', case when v_ts.timesheet_id is null then null else jsonb_build_object(
      'timesheet_id', v_ts.timesheet_id, 'status', v_ts.status, 'total_hours', v_ts.total_hours, 'note', v_ts.note,
      'submitted_at', v_ts.submitted_at, 'decided_at', v_ts.decided_at, 'rejection_reason', v_ts.rejection_reason,
      'revision_number', v_ts.revision_number, 'editable', v_ts.status in ('draft','rejected')) end,
    'entries', coalesce((select jsonb_agg(jsonb_build_object('entry_id', e.entry_id, 'project_id', e.project_id,
        'project_code', pr.project_code, 'project_name', pr.project_name, 'work_date', e.work_date, 'hours', e.hours,
        'description', e.description, 'is_billable', e.is_billable) order by e.work_date, pr.project_code)
      from wfo.wfo_timesheet_entry e join wfo.wfo_project pr on pr.organization_id = e.organization_id and pr.project_id = e.project_id
      where e.timesheet_id = v_ts.timesheet_id), '[]'::jsonb),
    -- Only projects the employee is assigned to during this week can be chosen.
    'assigned_projects', coalesce((select jsonb_agg(jsonb_build_object('project_id', a.project_id, 'project_code', a.project_code,
        'project_name', a.project_name, 'client_name', a.client_name, 'is_billable', a.billable) order by a.project_code)
      from (select distinct on (pr.project_id) pr.project_id, pr.project_code, pr.project_name, pr.client_name, ep.is_billable and pr.is_billable as billable
            from wfo.wfo_employee_project ep join wfo.wfo_project pr on pr.organization_id = ep.organization_id and pr.project_id = ep.project_id
            where ep.organization_id = v_org and ep.employee_id = v_emp and ep.status <> 'cancelled' and pr.status <> 'cancelled'
              and ep.start_date <= p_week_start + 6 and (ep.end_date is null or ep.end_date >= p_week_start)
            order by pr.project_id, ep.start_date desc) a), '[]'::jsonb),
    'history', coalesce((select jsonb_agg(jsonb_build_object('event_type', h.event_type, 'from_status', h.from_status, 'to_status', h.to_status,
        'revision_number', h.revision_number, 'reason', h.reason, 'occurred_at', h.occurred_at) order by h.occurred_at)
      from wfo.wfo_timesheet_history h where h.timesheet_id = v_ts.timesheet_id), '[]'::jsonb));
end $$;

-- p_entries: [{"project_id":uuid,"work_date":"YYYY-MM-DD","hours":number,"description":text?,"is_billable":bool?}, ...]
-- Replaces the whole week's entries (entry ids are regenerated on every save). A rejected timesheet reopens as draft.
create or replace function wfo.fn_save_my_timesheet(p_week_start date, p_entries jsonb, p_note text)
returns jsonb language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet; v_e record;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if p_entries is null or jsonb_typeof(p_entries) <> 'array' then raise exception 'p_entries must be a JSON array.' using errcode = '22023'; end if;
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  if not found then
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'CREATE') then
      raise exception 'Not authorized to create timesheets.' using errcode = '42501';
    end if;
    insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (v_org, v_emp, p_week_start)
      on conflict (organization_id, employee_id, week_start) do nothing;
    select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  elsif not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then
    raise exception 'Not authorized to update timesheets.' using errcode = '42501';
  end if;
  if v_ts.status in ('submitted','approved') then raise exception 'A % timesheet is locked.', v_ts.status using errcode = '55000'; end if;
  if v_ts.status = 'rejected' then update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id; end if;
  update wfo.wfo_timesheet set note = nullif(btrim(coalesce(p_note, '')), '') where timesheet_id = v_ts.timesheet_id;
  delete from wfo.wfo_timesheet_entry where timesheet_id = v_ts.timesheet_id;
  for v_e in select * from jsonb_to_recordset(p_entries) as x(project_id uuid, work_date date, hours numeric, description text, is_billable boolean) loop
    insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, work_date, hours, description, is_billable)
    values (v_ts.timesheet_id, v_org, v_emp, v_e.project_id, v_e.work_date, v_e.hours, nullif(btrim(coalesce(v_e.description, '')), ''),
      coalesce(v_e.is_billable, (select pr.is_billable from wfo.wfo_project pr where pr.organization_id = v_org and pr.project_id = v_e.project_id), true));
  end loop;
  return wfo.fn_my_timesheet(p_week_start);
end $$;

create or replace function wfo.fn_submit_my_timesheet(p_week_start date)
returns jsonb language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then
    raise exception 'Not authorized to submit timesheets.' using errcode = '42501';
  end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  if not found then raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514'; end if;
  if v_ts.status not in ('draft','rejected') then raise exception 'A % timesheet cannot be submitted.', v_ts.status using errcode = '55000'; end if;
  if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = v_ts.timesheet_id) then
    raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
  end if;
  if v_ts.status = 'rejected' then update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id; end if;
  update wfo.wfo_timesheet set status = 'submitted' where timesheet_id = v_ts.timesheet_id;
  return wfo.fn_my_timesheet(p_week_start);
end $$;

-- Managers see their direct reports; HR readers see the whole active organization. Drafts are never listed.
create or replace function wfo.fn_team_timesheets(p_week_start date, p_status text default null)
returns jsonb language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare
  v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id();
  v_hr_read boolean; v_team_read boolean; v_hr_appr boolean; v_team_appr boolean;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if p_status is not null and p_status not in ('submitted','approved','rejected') then raise exception 'Unknown status filter.' using errcode = '22023'; end if;
  v_hr_read := v_org is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'READ');
  v_team_read := v_org is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_TIMESHEET'], 'READ');
  if not (v_hr_read or v_team_read) then raise exception 'Not authorized to view team timesheets.' using errcode = '42501'; end if;
  v_hr_appr := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'APPROVE');
  v_team_appr := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_TIMESHEET'], 'APPROVE');
  return coalesce((select jsonb_agg(s.j order by s.last_name, s.first_name) from (
    select e.last_name, e.first_name, jsonb_build_object(
      'timesheet_id', t.timesheet_id, 'employee_id', e.employee_id, 'employee_number', e.employee_number,
      'first_name', e.first_name, 'last_name', e.last_name, 'manager_employee_id', e.manager_employee_id,
      'week_start', t.week_start, 'status', t.status, 'total_hours', t.total_hours, 'note', t.note,
      'submitted_at', t.submitted_at, 'decided_at', t.decided_at, 'rejection_reason', t.rejection_reason, 'revision_number', t.revision_number,
      'can_approve', coalesce(t.status = 'submitted' and e.employee_id is distinct from v_emp and e.auth_user_id is distinct from auth.uid()
                     and (v_hr_appr or (v_team_appr and v_emp is not null and e.manager_employee_id is not distinct from v_emp)), false),
      'entries', coalesce((select jsonb_agg(jsonb_build_object('work_date', en.work_date, 'project_code', pr.project_code,
          'project_name', pr.project_name, 'hours', en.hours, 'description', en.description, 'is_billable', en.is_billable)
          order by en.work_date, pr.project_code)
        from wfo.wfo_timesheet_entry en join wfo.wfo_project pr on pr.organization_id = en.organization_id and pr.project_id = en.project_id
        where en.timesheet_id = t.timesheet_id), '[]'::jsonb)) as j
    from wfo.wfo_timesheet t join wfo.wfo_employee e on e.organization_id = t.organization_id and e.employee_id = t.employee_id
    where t.organization_id = v_org and t.week_start = p_week_start and t.status <> 'draft'
      and (p_status is null or t.status = p_status)
      and (v_hr_read or e.manager_employee_id = v_emp)) s), '[]'::jsonb);
end $$;

-- p_decision: 'approved' | 'rejected'. HR APPROVE: anyone in the active organization. TEAM APPROVE: direct reports only.
-- Nobody reviews their own timesheet. A timesheet of another organization is simply "not found".
create or replace function wfo.fn_review_timesheet(p_timesheet_id uuid, p_decision text, p_reason text default null)
returns jsonb language plpgsql security definer set search_path = wfo, admin, pg_temp as $$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id();
        v_ts wfo.wfo_timesheet; v_e wfo.wfo_employee; v_decision text := lower(btrim(coalesce(p_decision, '')));
begin
  if v_decision not in ('approved','rejected') then raise exception 'Unknown decision.' using errcode = '22023'; end if;
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  select * into v_ts from wfo.wfo_timesheet where timesheet_id = p_timesheet_id and organization_id = v_org for update;
  if not found then raise exception 'Timesheet not found.' using errcode = 'P0002'; end if;
  select * into v_e from wfo.wfo_employee where organization_id = v_org and employee_id = v_ts.employee_id;
  if v_ts.employee_id is not distinct from v_emp or v_e.auth_user_id is not distinct from auth.uid() then
    raise exception 'You cannot review your own timesheet.' using errcode = '42501';
  end if;
  -- coalesce: a NULL manager must read as "not a report", never as an unknown that slips past `if not (...)`.
  if not coalesce(admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'APPROVE')
          or (v_emp is not null and v_e.manager_employee_id is not distinct from v_emp
              and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_TIMESHEET'], 'APPROVE')), false) then
    raise exception 'Not authorized to review this timesheet.' using errcode = '42501';
  end if;
  if v_ts.status <> 'submitted' then raise exception 'Only submitted timesheets can be reviewed (this one is %).', v_ts.status using errcode = '55000'; end if;
  if v_decision = 'rejected' and btrim(coalesce(p_reason, '')) = '' then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
  update wfo.wfo_timesheet set status = v_decision, rejection_reason = case when v_decision = 'rejected' then p_reason end
   where timesheet_id = v_ts.timesheet_id;
  return jsonb_build_object('timesheet_id', v_ts.timesheet_id, 'status', v_decision);
end $$;

revoke all on function wfo.fn_my_timesheet(date), wfo.fn_save_my_timesheet(date, jsonb, text), wfo.fn_submit_my_timesheet(date),
  wfo.fn_team_timesheets(date, text), wfo.fn_review_timesheet(uuid, text, text) from public, anon;
grant execute on function wfo.fn_my_timesheet(date), wfo.fn_save_my_timesheet(date, jsonb, text), wfo.fn_submit_my_timesheet(date),
  wfo.fn_team_timesheets(date, text), wfo.fn_review_timesheet(uuid, text, text) to authenticated;
-- Trigger functions are never called by clients.
revoke all on function wfo.fn_wfo_timesheet_guard(), wfo.fn_wfo_timesheet_record_history(), wfo.fn_wfo_timesheet_history_immutable(),
  wfo.fn_wfo_timesheet_entry_guard(), wfo.fn_wfo_timesheet_entry_total() from public, anon, authenticated;

-- ---------------------------------------------------------------- register WFO_MY_TIMESHEET (only when absent; no privileges)
-- component_key 'wfo.my-timesheet' is not in the frontend allowlist yet: until the screen ships it fails closed.
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name,
  interface_description, interface_type, route, component_key, is_navigable, display_order, status)
select a.application_id, m.module_id, null, 'WFO_MY_TIMESHEET', 'My Timesheet',
  'Weekly project timesheet for the signed-in employee.', 'PAGE', '/wfo/me/timesheets', 'wfo.my-timesheet', true, 30, true
from admin.application a join admin.application_module m on m.application_id = a.application_id and m.module_code = 'WFO_SELF'
where a.application_code = 'WFO'
  and not exists (select 1 from admin.application_interface i where i.application_id = a.application_id and i.interface_code = 'WFO_MY_TIMESHEET');

commit;
notify pgrst, 'reload schema';

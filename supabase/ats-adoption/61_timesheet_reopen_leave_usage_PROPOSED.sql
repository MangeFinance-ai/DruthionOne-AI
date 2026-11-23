-- PROPOSED -- NOT APPLIED. Payroll program, addendum items 7 to 13 (file 61): timesheet reopen, leave on the timesheet, the balance check, and leave usage written when a sheet is approved.
-- Records itself in supabase_migrations.schema_migrations as 20261112272000 (name timesheet_reopen_leave_usage). Apply AFTER the files already live; it does not need file 60. Needs no other file in this program.
-- It REPLACES five live functions behind md5 guards (the live md5 is checked against the text it was written from; the old definitions are saved in wfo.c61_backup for the rollback):
--   fn_wfo_timesheet_guard (trigger)               f59b39a20c7adcbef8f186532b818a8e -> 64a2c01aee833d4714e6fe69cf48af97   item 7: submitted -> draft and approved -> draft are allowed (revision + 1, as rejected -> draft already does)
--   fn_replace_timesheet_entries(uuid, jsonb)      410e7abed2bdecb67c1eaeeab445a2a4 -> df9011d4a7ae447bb9c4523e35c4e16e   a leave row names its leave type
--   fn_submit_my_timesheet(date)                   d6822816cb0dd53466001ec552caf82e -> 1c5d81f00d01a8a0622115a87b6277cf   item 11: the leave balance check, with the sentence you specified
--   fn_decide_leave_request(uuid,text,int,text)    925816b0b38ff4e2cc36bbab8465592c -> 6ef295f79b644ce776d54dea0a9845e7   item 10: approved leave is written into the week's draft timesheet; the result carries timesheet_flags
--   fn_my_timesheet(date)                          20055baa5df1b610bfc800a63eaaa097 -> ad14e2884b88450eb8479019489ce4b7   item 9: can_resubmit, locked_reason, leave_types with balances, available_projects, approved_leave, leave_flags
-- NEW OBJECTS
--   wfo_timesheet_entry.leave_type_id        a leave row (row_kind 'leave') must name an active leave type; no other row may. (There are no leave rows in production today: the preflight checks.)
--   wfo_leave_ledger.timesheet_id, usage_date, reverses_ledger_entry_id    a USAGE or USAGE_REVERSAL may now come from a timesheet instead of a leave request. The live check "USAGE and USAGE_REVERSAL <=> leave_request_id" is
--                                           replaced (the old one is saved) by "<=> a leave request OR a timesheet, never both". A reversal can be written once per usage (unique index): idempotent.
--   wfo_timesheet_leave_flag                 insert-only list of approved leave days that could not be written (sheet submitted or approved, or the day already full). RLS on, no grant; read through fn_my_timesheet.
--   fn_timesheet_leave_day_hours(org)        hours that make one leave day: 8. There is NO existing per-employee or per-organization setting for this in the database. The only existing values are the 8-hour daily cap in
--                                           fn_wfo_timesheet_daily_limit (c_max) and DAILY_MAXIMUM_HOURS / DEFAULT_DAILY_HOURS in TimesheetTab.tsx. This function is the one place to change it.
--   fn_timesheet_in_reopen_window(org, week_start, today)   the week's Monday is at most 14 days before the current Monday (organization time zone, fn_timesheet_local_date). Mondays are 7 days apart, so the
--                                           last allowed Monday is 14 days back and the next one is 21: there is no 15-day case.
--   fn_timesheet_pay_period_locked(org, week_start)   there is NO pay-period table (wfo_pay_period is file 45, not built). The only dated payroll table is wfo_payroll_run: a week is locked when a run that is not cancelled and is
--                                           processing, processed, paid or has approved_at set overlaps it (period_start <= week end and period_end >= week start).
--   fn_timesheet_leave_days(timesheet), fn_timesheet_leave_shortfall(timesheet), fn_timesheet_days_text(n)   helpers (days = hours / 8, at most 1 a day; "covered" = an approved request of the same type spans the day).
--   fn_reopen_my_timesheet(week_start)       the signed-in person reopens their own submitted or approved week: inside the window only; outside it the answer is "Ask HR to reopen this week.".
--   fn_hr_reopen_timesheet(timesheet_id)     reopens any week outside the window, for a person holding APPROVE on WFO_HR_TIMESHEET (a guess: it is the existing HR timesheet approval privilege; say if it should be HR Admin only through a new
--                                           grant). Refuses the caller's own sheet. Both refuse a week locked by an approved payroll run.
--   trg_wfo_timesheet_leave_usage            AFTER UPDATE OF status on wfo_timesheet: submitted -> approved writes ONE USAGE per employee, day and leave type (amount = minus the day's fraction), skipping a day an approved request of
--                                           the same type already deducted and a day that is not a working day; approved -> draft writes a USAGE_REVERSAL for each such USAGE (once). It fires for every approval path, because it sits on the table.
--   fn_timesheet_autofill_leave(request)     used by fn_decide_leave_request: for each working day of the approved request, a leave row (hours = min(8, 8 - hours already on that day), description "Approved leave: <type>") in the
--                                           week's draft (or rejected, which the employee can edit: a guess) timesheet, creating a draft sheet if none exists; nothing is written to a submitted or approved sheet, which is flagged instead.
-- NOT DONE (file 62 does them): cancelling an approved leave request removing its rows; half-day leave; Team Timesheets' Revision chip is screen
--   work (fn_team_timesheets already returns revision_number); a reopened week leaves the approver's list because a draft is not listed; no notification is sent.
-- Errors: 23514 (rules), 42501 (privilege, own record), 55000 (state), P0002, 28000.

begin;

do $preflight$
declare v_n integer;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112272000') then
    raise exception 'TS_DRIFT: ledger row 20261112272000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_timesheet_guard()')) is distinct from 'f59b39a20c7adcbef8f186532b818a8e' then
    raise exception 'TS_DRIFT: the stored body of wfo.fn_wfo_timesheet_guard() is not the one this file was written against (md5 f59b39a20c7adcbef8f186532b818a8e). Send the live definition. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)')) is distinct from '410e7abed2bdecb67c1eaeeab445a2a4' then
    raise exception 'TS_DRIFT: the stored body of wfo.fn_replace_timesheet_entries(uuid,jsonb) is not the one this file was written against (md5 410e7abed2bdecb67c1eaeeab445a2a4). Send the live definition. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_timesheet(date)')) is distinct from 'd6822816cb0dd53466001ec552caf82e' then
    raise exception 'TS_DRIFT: the stored body of wfo.fn_submit_my_timesheet(date) is not the one this file was written against (md5 d6822816cb0dd53466001ec552caf82e). Send the live definition. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)')) is distinct from '925816b0b38ff4e2cc36bbab8465592c' then
    raise exception 'TS_DRIFT: the stored body of wfo.fn_decide_leave_request(uuid,text,integer,text) is not the one this file was written against (md5 925816b0b38ff4e2cc36bbab8465592c). Send the live definition. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_timesheet(date)')) is distinct from '20055baa5df1b610bfc800a63eaaa097' then
    raise exception 'TS_DRIFT: the stored body of wfo.fn_my_timesheet(date) is not the one this file was written against (md5 20055baa5df1b610bfc800a63eaaa097). Send the live definition. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_timesheet_entry where row_kind = 'leave') then
    raise exception 'TS_DRIFT: leave rows already exist on timesheets; the leave_type_id rule cannot be added over them. Send the rows. Nothing was changed.';
  end if;
  select count(*) into v_n from pg_constraint c where c.conrelid = 'wfo.wfo_leave_ledger'::regclass and c.contype = 'c'
     and pg_get_constraintdef(c.oid) like '%USAGE_REVERSAL%' and pg_get_constraintdef(c.oid) like '%leave_request_id IS NOT NULL%' and pg_get_constraintdef(c.oid) not like '%ENTITLEMENT%';
  if v_n <> 1 then
    raise exception 'TS_DRIFT: expected exactly one ledger check tying USAGE and USAGE_REVERSAL to leave_request_id, found %. Nothing was changed.', v_n;
  end if;
  if to_regclass('wfo.wfo_payroll_run') is null or to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)') is null or to_regprocedure('wfo.fn_current_employee_id()') is null then
    raise exception 'TS_DRIFT: wfo_payroll_run, fn_leave_resolve_request or fn_current_employee_id is missing. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_leave_ledger' and column_name in ('timesheet_id', 'usage_date', 'reverses_ledger_entry_id'))
     or exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_timesheet_entry' and column_name in ('leave_type_id', 'leave_request_id')) then
    raise exception 'TS_DRIFT: a column this file adds already exists. Nothing was changed.';
  end if;
end $preflight$;

-- Save what is replaced, for the rollback.
create table wfo.c61_backup (kind text not null, name text not null, def text not null);
revoke all on table wfo.c61_backup from public, anon, authenticated;
insert into wfo.c61_backup (kind, name, def)
select 'function', v.sig, pg_get_functiondef(to_regprocedure(v.sig)) from (values ('guard', 'wfo.fn_wfo_timesheet_guard()'), ('replace', 'wfo.fn_replace_timesheet_entries(uuid,jsonb)'), ('submit', 'wfo.fn_submit_my_timesheet(date)'), ('decide', 'wfo.fn_decide_leave_request(uuid,text,integer,text)'), ('mine', 'wfo.fn_my_timesheet(date)')) v (k, sig);
insert into wfo.c61_backup (kind, name, def)
select 'constraint', c.conname, pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'wfo.wfo_leave_ledger'::regclass and c.contype = 'c'
   and pg_get_constraintdef(c.oid) like '%USAGE_REVERSAL%' and pg_get_constraintdef(c.oid) like '%leave_request_id IS NOT NULL%' and pg_get_constraintdef(c.oid) not like '%ENTITLEMENT%';

-- Columns -------------------------------------------------------------------------------------------------------------------------------------------------
alter table wfo.wfo_timesheet_entry add column leave_type_id uuid references wfo.wfo_leave_type (leave_type_id);
alter table wfo.wfo_timesheet_entry add constraint wfo_timesheet_entry_leave_type_chk check ((row_kind = 'leave') = (leave_type_id is not null));
-- 11 Nov (owner): a row written from an approved request remembers WHICH request (file 62 deletes by it when the request is cancelled; no description matching). ON DELETE SET NULL keeps the row if a request is ever deleted.
alter table wfo.wfo_timesheet_entry add column leave_request_id uuid references wfo.wfo_leave_request (leave_request_id) on delete set null;
alter table wfo.wfo_timesheet_entry add constraint wfo_timesheet_entry_leave_request_chk check (leave_request_id is null or row_kind = 'leave');
create index ix_wfo_timesheet_entry_leave_request on wfo.wfo_timesheet_entry (leave_request_id) where leave_request_id is not null;

alter table wfo.wfo_leave_ledger
  add column timesheet_id uuid,
  add column usage_date date,
  add column reverses_ledger_entry_id uuid references wfo.wfo_leave_ledger (ledger_entry_id);
do $swap$
declare v_name text;
begin
  select name into v_name from wfo.c61_backup where kind = 'constraint';
  execute format('alter table wfo.wfo_leave_ledger drop constraint %I', v_name);
end $swap$;
alter table wfo.wfo_leave_ledger
  add constraint wfo_leave_ledger_usage_source_chk check ((entry_type in ('USAGE', 'USAGE_REVERSAL')) = (leave_request_id is not null or timesheet_id is not null) and not (leave_request_id is not null and timesheet_id is not null)),
  add constraint wfo_leave_ledger_timesheet_day_chk check ((timesheet_id is null) = (usage_date is null)),
  add constraint wfo_leave_ledger_reversal_chk check ((entry_type = 'USAGE_REVERSAL') or reverses_ledger_entry_id is null);
create unique index ux_wfo_leave_ledger_reversal on wfo.wfo_leave_ledger (reverses_ledger_entry_id) where reverses_ledger_entry_id is not null;
create index ix_wfo_leave_ledger_timesheet on wfo.wfo_leave_ledger (timesheet_id) where timesheet_id is not null;

create table wfo.wfo_timesheet_leave_flag (
  flag_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_id uuid not null,
  leave_request_id uuid not null,
  week_start date not null,
  work_date date not null,
  reason text not null check (reason in ('SHEET_SUBMITTED', 'SHEET_APPROVED', 'DAY_FULL')),
  created_at timestamptz not null default now(),
  constraint wfo_timesheet_leave_flag_unique unique (leave_request_id, work_date, reason)
);
alter table wfo.wfo_timesheet_leave_flag enable row level security;
revoke all on table wfo.wfo_timesheet_leave_flag from public, anon, authenticated;

-- Helpers -------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_timesheet_leave_day_hours(p_org bigint) returns numeric
language sql immutable as $f$ select 8::numeric $f$;

create function wfo.fn_timesheet_days_text(p_days numeric) returns text
language sql immutable as $f$ select case when p_days = trunc(p_days) then trunc(p_days)::text else rtrim(round(p_days, 2)::text, '0') end $f$;

create function wfo.fn_timesheet_in_reopen_window(p_org bigint, p_week_start date, p_today date default null) returns boolean
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_today date := coalesce(p_today, wfo.fn_timesheet_local_date(p_org, now())); v_cur date;
begin
  v_cur := v_today - (extract(isodow from v_today)::integer - 1);
  return p_week_start >= v_cur - 14;
end
$f$;

create function wfo.fn_timesheet_pay_period_locked(p_org bigint, p_week_start date) returns boolean
language sql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
  select exists (select 1 from wfo.wfo_payroll_run r
                  where r.organization_id = p_org and r.status <> 'cancelled'
                    and (r.status in ('processing', 'processed', 'paid') or r.approved_at is not null)
                    and r.period_start <= p_week_start + 6 and r.period_end >= p_week_start)
$f$;

create function wfo.fn_timesheet_leave_days(p_timesheet_id uuid)
returns table (work_date date, leave_type_id uuid, leave_type_name text, days numeric, covered boolean)
language sql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
  select e.work_date, e.leave_type_id, lt.leave_type_name,
         round(least(1, sum(e.hours) / wfo.fn_timesheet_leave_day_hours(e.organization_id)), 2),
         exists (select 1 from wfo.wfo_leave_request r where r.organization_id = e.organization_id and r.employee_id = e.employee_id and r.leave_type_id = e.leave_type_id
                    and r.status = 'approved' and e.work_date between r.start_date and r.end_date)
    from wfo.wfo_timesheet_entry e join wfo.wfo_leave_type lt on lt.leave_type_id = e.leave_type_id
   where e.timesheet_id = p_timesheet_id and e.row_kind = 'leave'
   group by e.work_date, e.leave_type_id, lt.leave_type_name, e.organization_id, e.employee_id
$f$;

create function wfo.fn_timesheet_leave_shortfall(p_timesheet_id uuid)
returns table (leave_type_id uuid, leave_type_name text, leave_year integer, available numeric, used numeric)
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_ts wfo.wfo_timesheet; v_d record; v_res record; v_key text; v_acc jsonb := '{}'::jsonb; v_cur jsonb; k text;
begin
  select * into v_ts from wfo.wfo_timesheet where timesheet_id = p_timesheet_id;
  if not found then return; end if;
  for v_d in select * from wfo.fn_timesheet_leave_days(p_timesheet_id) d where not d.covered and d.days > 0 order by d.work_date loop
    begin
      select * into v_res from wfo.fn_leave_resolve_request(v_ts.organization_id, v_ts.employee_id, v_d.leave_type_id, v_d.work_date, v_d.work_date, null, false);
    exception when others then
      if sqlerrm like '%no working days%' then continue; end if;  -- a weekend or holiday row takes nothing from the balance
      raise exception 'You can''t use % on % : %', v_d.leave_type_name, to_char(v_d.work_date, 'Dy FMDD Mon'), sqlerrm using errcode = '23514';
    end;
    v_key := v_d.leave_type_id::text || '|' || v_res.o_leave_year::text;
    v_cur := coalesce(v_acc -> v_key, jsonb_build_object('name', v_d.leave_type_name, 'type', v_d.leave_type_id, 'year', v_res.o_leave_year, 'available', v_res.o_available, 'negative', v_res.o_allow_negative, 'used', 0));
    v_cur := jsonb_set(v_cur, '{used}', to_jsonb((v_cur ->> 'used')::numeric + v_d.days));
    v_acc := jsonb_set(v_acc, array[v_key], v_cur);
  end loop;
  for k in select jsonb_object_keys(v_acc) loop
    v_cur := v_acc -> k;
    if not (v_cur ->> 'negative')::boolean and (v_cur ->> 'used')::numeric > (v_cur ->> 'available')::numeric then
      leave_type_id := (v_cur ->> 'type')::uuid; leave_type_name := v_cur ->> 'name'; leave_year := (v_cur ->> 'year')::integer;
      available := (v_cur ->> 'available')::numeric; used := (v_cur ->> 'used')::numeric;
      return next;
    end if;
  end loop;
end
$f$;

-- Replaced functions (md5 guarded above) --------------------------------------------------------------------------------------------------------------
create or replace function wfo.fn_wfo_timesheet_guard() returns trigger
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
begin
  if tg_op = 'INSERT' then
    if new.status <> 'draft' then raise exception 'Timesheets are created as draft.' using errcode = '23514'; end if;
    new.total_hours := 0; new.revision_number := 1;
    new.submitted_at := null; new.submitted_by_auth_user_id := null; new.decided_at := null; new.decided_by_auth_user_id := null; new.rejection_reason := null;
    return new;
  end if;
  if new.week_start is distinct from old.week_start then raise exception 'wfo_timesheet.week_start is immutable.' using errcode = '23514'; end if;

  -- The weekly total is never client-supplied. Frozen rows keep theirs (legacy rows may carry hours without entries).
  if old.status in ('submitted','approved') then new.total_hours := old.total_hours;
  else select coalesce(sum(hours), 0) into new.total_hours from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id;
  end if;

  if new.status = old.status then
    if old.status in ('submitted','approved') then
      if new.note is distinct from old.note or new.submitted_at is distinct from old.submitted_at or new.submitted_by_auth_user_id is distinct from old.submitted_by_auth_user_id
         or new.decided_at is distinct from old.decided_at or new.decided_by_auth_user_id is distinct from old.decided_by_auth_user_id
         or new.rejection_reason is distinct from old.rejection_reason or new.revision_number is distinct from old.revision_number then
        raise exception 'A % timesheet is locked.', old.status using errcode = '55000';
      end if;
    else  -- draft / rejected: only the note and the computed total may move
      new.submitted_at := old.submitted_at; new.submitted_by_auth_user_id := old.submitted_by_auth_user_id; new.decided_at := old.decided_at;
      new.decided_by_auth_user_id := old.decided_by_auth_user_id; new.rejection_reason := old.rejection_reason; new.revision_number := old.revision_number;
    end if;
    return new;
  end if;

  -- File 61 (addendum item 7): submitted -> draft (withdraw or reopen) and approved -> draft (reopen) are allowed, besides the old four. Who may do either is decided by
  -- the functions fn_reopen_my_timesheet and fn_hr_reopen_timesheet, not here (the table has no direct UPDATE grant for users).
  if (old.status, new.status) not in (('draft','submitted'), ('submitted','approved'), ('submitted','rejected'), ('rejected','draft'), ('submitted','draft'), ('approved','draft')) then
    raise exception 'Invalid timesheet status change % -> %.', old.status, new.status using errcode = '23514';
  end if;
  new.revision_number := old.revision_number; new.submitted_at := old.submitted_at; new.submitted_by_auth_user_id := old.submitted_by_auth_user_id;
  new.decided_at := old.decided_at; new.decided_by_auth_user_id := old.decided_by_auth_user_id;
  if new.status = 'submitted' then
    if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = new.timesheet_id) then
      raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
    end if;
    new.submitted_at := now(); new.submitted_by_auth_user_id := auth.uid();
    new.decided_at := null; new.decided_by_auth_user_id := null; new.rejection_reason := null;
  elsif new.status in ('approved','rejected') then
    if auth.uid() is not null and exists (select 1 from wfo.wfo_employee e where e.employee_id = new.employee_id and e.auth_user_id = auth.uid()) then
      raise exception 'You cannot review your own timesheet.' using errcode = '42501';
    end if;
    if new.status = 'rejected' then
      new.rejection_reason := nullif(btrim(coalesce(new.rejection_reason, '')), '');
      if new.rejection_reason is null then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
    else new.rejection_reason := null; end if;
    new.decided_at := now(); new.decided_by_auth_user_id := auth.uid();
  else  -- to draft: rejected, submitted or approved
    new.revision_number := old.revision_number + 1;
    if old.status in ('submitted', 'approved') then
      new.decided_at := null; new.decided_by_auth_user_id := null; new.rejection_reason := null;
    end if;
  end if;
  return new;
end 
$f$;

create or replace function wfo.fn_replace_timesheet_entries(p_timesheet_id uuid, p_entries jsonb) returns numeric
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
DECLARE
    v_uid uuid := auth.uid();
    v_org bigint := admin.fn_caller_organization_id();
    v_emp uuid := wfo.fn_current_employee_id();
    v_e           record;
    v_billable    boolean;
    v_total_hours numeric := 0;
    v_req_id      uuid;
BEGIN
    IF v_uid IS NULL OR v_org IS NULL OR v_emp IS NULL THEN RAISE EXCEPTION 'Active employee session required.' USING ERRCODE='42501'; END IF;
    IF admin.fn_session_must_change_password() THEN RAISE EXCEPTION 'You must change your temporary password before using this service.' USING ERRCODE='42501', HINT='must_change_password'; END IF;
    IF NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'UPDATE') THEN RAISE EXCEPTION 'Not authorized to save timesheets.' USING ERRCODE='42501'; END IF;
    IF NOT EXISTS (SELECT 1 FROM wfo.wfo_employee e WHERE e.employee_id=v_emp AND e.organization_id=v_org AND e.employment_status IN ('active','on_leave','on_notice')) THEN RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE='42501'; END IF;
    DELETE FROM wfo.wfo_timesheet_entry WHERE timesheet_id = p_timesheet_id AND organization_id=v_org AND employee_id=v_emp;

    IF p_entries IS NOT NULL AND jsonb_array_length(p_entries) > 0 THEN
        FOR v_e IN
            SELECT *
            FROM jsonb_to_recordset(p_entries) AS x(
                project_id    uuid,
                row_kind      text,
                work_date     date,
                hours         numeric,
                description   text,
                leave_type_id uuid
            )
        LOOP
            IF v_e.project_id IS NULL THEN
                v_billable := false;
            ELSE
                SELECT (pr.billing_type_code IS NOT NULL) INTO v_billable
                FROM mfin.project pr
                WHERE pr.id = v_e.project_id AND pr.organization_id = v_org;
                IF NOT FOUND THEN v_billable := false; END IF;
            END IF;

            -- File 61: a leave row names its leave type (an active type of this organization); other rows never carry one.
            IF v_e.row_kind = 'leave' THEN
                IF v_e.leave_type_id IS NULL OR NOT EXISTS (SELECT 1 FROM wfo.wfo_leave_type lt WHERE lt.leave_type_id = v_e.leave_type_id AND lt.organization_id = v_org AND lt.is_active) THEN
                    RAISE EXCEPTION 'Choose the leave type for each absence row.' USING ERRCODE='23514';
                END IF;
            ELSE
                v_e.leave_type_id := NULL;
            END IF;

            -- 11 Nov: a leave row remembers the approved request that covers its day (so cancelling that request removes it). Derived here, never taken from the client.
            v_req_id := NULL;
            IF v_e.row_kind = 'leave' THEN
                SELECT r.leave_request_id INTO v_req_id FROM wfo.wfo_leave_request r
                 WHERE r.organization_id = v_org AND r.employee_id = v_emp AND r.leave_type_id = v_e.leave_type_id AND r.status = 'approved' AND v_e.work_date BETWEEN r.start_date AND r.end_date
                 ORDER BY r.start_date LIMIT 1;
            END IF;

            INSERT INTO wfo.wfo_timesheet_entry (
                timesheet_id, organization_id, employee_id,
                project_id, row_kind, work_date, hours, description, is_billable, leave_type_id, leave_request_id
            ) VALUES (
                p_timesheet_id, v_org, v_emp,
                v_e.project_id, COALESCE(v_e.row_kind, CASE WHEN v_e.project_id IS NULL THEN 'internal' ELSE 'project' END), v_e.work_date, v_e.hours, v_e.description, v_billable, v_e.leave_type_id, v_req_id
            );

            v_total_hours := v_total_hours + COALESCE(v_e.hours, 0);
        END LOOP;
    END IF;

    RETURN v_total_hours;
END;
$f$;

create or replace function wfo.fn_submit_my_timesheet(p_week_start date) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
        v_today date; v_future date; v_short record;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode='42501', hint='must_change_password'; end if;
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then
    raise exception 'Not authorized to submit timesheets.' using errcode = '42501';
  end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  if not exists (select 1 from wfo.wfo_employee e where e.employee_id=v_emp and e.organization_id=v_org and e.employment_status in ('active','on_leave','on_notice')) then raise exception 'The employee is not active in this organization.' using errcode='42501'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  if not found then raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514'; end if;
  if v_ts.status not in ('draft','rejected') then raise exception 'A % timesheet cannot be submitted.', v_ts.status using errcode = '55000'; end if;
  v_today := wfo.fn_timesheet_local_date(v_org, now());
  if v_today < wfo.fn_timesheet_submit_from(p_week_start) then
    raise exception 'You can submit this week from %.', to_char(wfo.fn_timesheet_submit_from(p_week_start), 'Dy FMDD Mon') using errcode = '55000';
  end if;
  -- A draft saved before the entry guard existed may still hold future work hours.
  select min(e.work_date) into v_future from wfo.wfo_timesheet_entry e
   where e.timesheet_id = v_ts.timesheet_id and e.row_kind not in ('leave','holiday') and e.work_date > v_today;
  if v_future is not null then
    raise exception 'You can''t record work hours for a future date (%).', to_char(v_future, 'Dy FMDD Mon') using errcode = '23514';
  end if;
  if not exists (select 1 from wfo.wfo_timesheet_entry where timesheet_id = v_ts.timesheet_id) then
    raise exception 'An empty timesheet cannot be submitted.' using errcode = '23514';
  end if;
  -- File 61 (addendum item 11): leave lines that no approved request covers may not exceed the available balance, unless the policy allows a negative balance.
  select s.leave_type_name, s.available, s.used into v_short from wfo.fn_timesheet_leave_shortfall(v_ts.timesheet_id) s order by s.leave_type_name limit 1;
  if found then
    raise exception 'You don''t have enough % for this week. Available: % days. This sheet uses % days. Request leave and get it approved first, then submit.',
      v_short.leave_type_name, wfo.fn_timesheet_days_text(v_short.available), wfo.fn_timesheet_days_text(v_short.used) using errcode = '23514', hint = 'leave_balance';
  end if;
  if v_ts.status = 'rejected' then update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id; end if;
  update wfo.wfo_timesheet set status = 'submitted' where timesheet_id = v_ts.timesheet_id;
  return wfo.fn_my_timesheet(p_week_start);
end 
$f$;

create or replace function wfo.fn_decide_leave_request(p_leave_request_id uuid, p_decision text, p_expected_revision integer, p_reason text default null) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org      bigint;
  v_caller   uuid;
  v_req      wfo.wfo_leave_request;
  v_emp      record;
  v_hr       boolean;
  v_mgr      boolean;
  v_balance  numeric;
  v_entitled boolean;
  v_pending  numeric;
  v_pol      record;
  v_flags    jsonb := '[]'::jsonb;
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if p_decision is null or p_decision not in ('approved', 'rejected') then
    raise exception 'Decision must be approved or rejected.' using errcode = '22023';
  end if;

  select * into v_req from wfo.wfo_leave_request where organization_id = v_org and leave_request_id = p_leave_request_id for update;
  if not found then raise exception 'Leave request not found.' using errcode = 'P0002'; end if;

  v_caller := wfo.fn_current_employee_id();
  select e.manager_employee_id, e.auth_user_id into v_emp from wfo.wfo_employee e
   where e.organization_id = v_org and e.employee_id = v_req.employee_id;
  if v_req.employee_id = v_caller or v_emp.auth_user_id = auth.uid() then
    raise exception 'You cannot decide your own leave request.' using errcode = '42501';
  end if;
  v_hr  := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LEAVE'], 'APPROVE');
  v_mgr := v_caller is not null and v_emp.manager_employee_id = v_caller
           and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_LEAVE'], 'APPROVE');
  if not (v_hr or v_mgr) then
    raise exception 'Not authorized to decide this leave request.' using errcode = '42501';
  end if;
  if v_req.status <> 'pending' then
    raise exception 'Only pending leave requests can be decided (this one is %).', v_req.status using errcode = '55000';
  end if;
  if p_expected_revision is distinct from v_req.revision_number then
    raise exception 'This leave request has changed (now revision %); reload and try again.', v_req.revision_number using errcode = '40001';
  end if;

  if p_decision = 'rejected' then
    if btrim(coalesce(p_reason, '')) = '' then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
    update wfo.wfo_leave_request
       set status = 'rejected', decided_at = now(), decided_by = auth.uid(), decision_note = btrim(p_reason),
           revision_number = revision_number + 1
     where leave_request_id = v_req.leave_request_id;
  else
    perform pg_advisory_xact_lock(hashtextextended('wfo.leave:' || v_req.employee_id::text, 0));
    select p.allow_negative, p.annual_entitlement into v_pol from wfo.wfo_leave_policy p where p.leave_policy_id = v_req.leave_policy_id;
    select coalesce(sum(l.amount), 0), coalesce(bool_or(l.entry_type = 'ENTITLEMENT'), false) into v_balance, v_entitled
      from wfo.wfo_leave_ledger l
     where l.organization_id = v_org and l.employee_id = v_req.employee_id and l.leave_type_id = v_req.leave_type_id
       and l.leave_year = v_req.leave_year;
    if not v_entitled then v_balance := v_balance + v_pol.annual_entitlement; end if;
    select coalesce(sum(q.days), 0) into v_pending
      from wfo.wfo_leave_request q
     where q.organization_id = v_org and q.employee_id = v_req.employee_id and q.leave_type_id = v_req.leave_type_id
       and q.leave_year = v_req.leave_year and q.status = 'pending' and q.leave_request_id <> v_req.leave_request_id;
    if not v_pol.allow_negative and v_balance - v_pending < v_req.days then
      raise exception 'Insufficient leave balance to approve: % day(s) available, % requested.', v_balance - v_pending, v_req.days using errcode = '23514';
    end if;
    insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_request_id, leave_policy_id)
    values (v_org, v_req.employee_id, v_req.leave_type_id, v_req.leave_year, 'USAGE', -v_req.days, v_req.leave_request_id, v_req.leave_policy_id);
    update wfo.wfo_leave_request
       set status = 'approved', decided_at = now(), decided_by = auth.uid(), decision_note = nullif(btrim(p_reason), ''),
           revision_number = revision_number + 1
     where leave_request_id = v_req.leave_request_id;
    -- File 61 (addendum item 10): write the approved days into the employee's draft timesheets. A submitted or approved week is left alone and flagged.
    v_flags := wfo.fn_timesheet_autofill_leave(v_req.leave_request_id);
  end if;
  return jsonb_build_object('leave_request_id', v_req.leave_request_id, 'status', p_decision, 'revision_number', v_req.revision_number + 1, 'timesheet_flags', v_flags);
end 
$f$;

create or replace function wfo.fn_my_timesheet(p_week_start date) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
DECLARE
    v_org bigint := admin.fn_caller_organization_id();
    v_emp uuid   := wfo.fn_current_employee_id();
    v_ts  wfo.wfo_timesheet;
    v_today date;
    v_in_window boolean;
    v_pay_locked boolean;
    v_locked text;
    v_assigned jsonb;
    v_types jsonb := '[]'::jsonb;
    v_lt record;
    v_res record;
BEGIN
    IF p_week_start IS NULL OR extract(isodow FROM p_week_start) <> 1 THEN
        RAISE EXCEPTION 'week_start must be a Monday.' USING ERRCODE = '22023';
    END IF;
    IF admin.fn_session_must_change_password() THEN RAISE EXCEPTION 'You must change your temporary password before using this service.' USING ERRCODE = '42501', HINT = 'must_change_password'; END IF;
    IF v_org IS NULL OR NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'READ') THEN
        RAISE EXCEPTION 'Not authorized to view timesheets.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL THEN RAISE EXCEPTION 'No employee record for the signed-in user in the active organization.' USING ERRCODE = 'P0002'; END IF;
    IF NOT EXISTS (SELECT 1 FROM wfo.wfo_employee e WHERE e.employee_id = v_emp AND e.organization_id = v_org AND e.employment_status IN ('active','on_leave','on_notice')) THEN RAISE EXCEPTION 'The employee is not active in this organization.' USING ERRCODE = '42501'; END IF;

    SELECT * INTO v_ts
    FROM wfo.wfo_timesheet
    WHERE organization_id = v_org AND employee_id = v_emp AND week_start = p_week_start;

    v_today := wfo.fn_timesheet_local_date(v_org, now());
    v_in_window := wfo.fn_timesheet_in_reopen_window(v_org, p_week_start, v_today);
    v_pay_locked := wfo.fn_timesheet_pay_period_locked(v_org, p_week_start);
    -- Why a submitted or approved week cannot be reopened by its owner (null when it can, or when the week is still editable).
    v_locked := CASE WHEN v_ts.timesheet_id IS NULL OR v_ts.status NOT IN ('submitted','approved') THEN NULL
                     WHEN v_pay_locked THEN 'PAY_PERIOD_APPROVED'
                     WHEN NOT v_in_window THEN 'OUTSIDE_WINDOW'
                     ELSE NULL END;

    v_assigned := (
            SELECT jsonb_agg(row ORDER BY row->>'sort_key')
            FROM (
                SELECT jsonb_build_object(
                    'project_id',   NULL,
                    'project_code', 'INTERNAL',
                    'project_name', 'Internal / Administrative',
                    'client_name',  NULL,
                    'is_billable',  false
                ) || jsonb_build_object('sort_key', '0_INTERNAL') AS row

                UNION ALL

                SELECT jsonb_build_object(
                    'project_id',   a.project_id,
                    'project_code', a.project_code,
                    'project_name', a.project_name,
                    'client_name',  a.client_name,
                    'is_billable',  a.billable
                ) || jsonb_build_object('sort_key', '1_' || a.project_code) AS row
                FROM (
                    SELECT DISTINCT ON (pr.id)
                        pr.id          AS project_id,
                        pr.project_code,
                        pr.project_name,
                        c.customer_name AS client_name,
                        ep.is_billable AND (pr.billing_type_code IS NOT NULL) AS billable
                    FROM wfo.wfo_employee_project ep
                    JOIN mfin.project pr
                        ON pr.id = ep.project_id
                       AND pr.organization_id = ep.organization_id
                    LEFT JOIN mfin.customer c ON c.id = pr.customer_id
                    WHERE ep.organization_id = v_org
                      AND ep.employee_id = v_emp
                      AND ep.status <> 'cancelled'
                      AND pr.lifecycle_status_code <> 'CANCELLED'
                      AND ep.start_date <= p_week_start + 6
                      AND (ep.end_date IS NULL OR ep.end_date >= p_week_start)
                    ORDER BY pr.id, ep.start_date DESC
                ) a
            ) sub
    );

    -- Leave types of the organization with the balance available for this week (the same rule as a leave request: fn_leave_resolve_request).
    FOR v_lt IN SELECT lt.leave_type_id, lt.leave_type_code, lt.leave_type_name, lt.is_paid FROM wfo.wfo_leave_type lt WHERE lt.organization_id = v_org AND lt.is_active ORDER BY lt.leave_type_name LOOP
        BEGIN
            SELECT * INTO v_res FROM wfo.fn_leave_resolve_request(v_org, v_emp, v_lt.leave_type_id, p_week_start, p_week_start + 6, NULL, false);
        EXCEPTION WHEN OTHERS THEN
            BEGIN
                SELECT * INTO v_res FROM wfo.fn_leave_resolve_request(v_org, v_emp, v_lt.leave_type_id, p_week_start, p_week_start, NULL, false);
            EXCEPTION WHEN OTHERS THEN
                v_types := v_types || jsonb_build_array(jsonb_build_object('leave_type_id', v_lt.leave_type_id, 'leave_type_code', v_lt.leave_type_code, 'leave_type_name', v_lt.leave_type_name,
                    'is_paid', v_lt.is_paid, 'available', NULL, 'allow_negative', NULL, 'unavailable_reason', SQLERRM));
                CONTINUE;
            END;
        END;
        v_types := v_types || jsonb_build_array(jsonb_build_object('leave_type_id', v_lt.leave_type_id, 'leave_type_code', v_lt.leave_type_code, 'leave_type_name', v_lt.leave_type_name,
            'is_paid', v_lt.is_paid, 'available', v_res.o_available, 'allow_negative', v_res.o_allow_negative, 'unavailable_reason', NULL));
    END LOOP;

    RETURN jsonb_build_object(
        'week_start', p_week_start,
        'today',       v_today,
        'submit_from', wfo.fn_timesheet_submit_from(p_week_start),

        'timesheet', CASE WHEN v_ts.timesheet_id IS NULL THEN NULL ELSE jsonb_build_object(
            'timesheet_id',    v_ts.timesheet_id,
            'status',          v_ts.status,
            'total_hours',     v_ts.total_hours,
            'note',            v_ts.note,
            'submitted_at',    v_ts.submitted_at,
            'decided_at',      v_ts.decided_at,
            'rejection_reason',v_ts.rejection_reason,
            'revision_number', v_ts.revision_number,
            'editable',        v_ts.status IN ('draft','rejected'),
            'can_resubmit',    v_ts.status IN ('submitted','approved') AND v_locked IS NULL,
            'locked_reason',   v_locked
        ) END,

        'entries', COALESCE((
            SELECT jsonb_agg(
                jsonb_build_object(
                    'entry_id',    e.entry_id,
                    'project_id',  e.project_id,
                    'row_kind',    e.row_kind,
                    'leave_type_id', e.leave_type_id,
                    'project_code', COALESCE(pr.project_code, 'INTERNAL'),
                    'project_name', COALESCE(pr.project_name, 'Internal / Administrative'),
                    'work_date',   e.work_date,
                    'hours',       e.hours,
                    'description', e.description,
                    'is_billable', e.is_billable
                ) ORDER BY e.work_date, COALESCE(pr.project_code, 'INTERNAL')
            )
            FROM wfo.wfo_timesheet_entry e
            LEFT JOIN mfin.project pr
                ON pr.id = e.project_id
               AND pr.organization_id = e.organization_id
            WHERE e.timesheet_id = v_ts.timesheet_id
        ), '[]'::jsonb),

        'assigned_projects', v_assigned,

        -- Assigned projects that are not already a row on this sheet (Internal is always offered separately). Empty when the employee has no assignment.
        'available_projects', COALESCE((
            SELECT jsonb_agg(p ORDER BY p->>'project_code')
            FROM jsonb_array_elements(v_assigned) p
            WHERE p->>'project_id' IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM wfo.wfo_timesheet_entry e WHERE e.timesheet_id = v_ts.timesheet_id AND e.project_id = (p->>'project_id')::uuid)
        ), '[]'::jsonb),

        'leave_types', v_types,

        -- Working days of this week covered by an approved leave request (the calendar of the request decides weekends and holidays).
        'approved_leave', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('work_date', g.d::date, 'leave_type_id', r.leave_type_id, 'leave_type_name', lt.leave_type_name, 'leave_request_id', r.leave_request_id) ORDER BY g.d, lt.leave_type_name)
            FROM wfo.wfo_leave_request r
            JOIN wfo.wfo_leave_type lt ON lt.leave_type_id = r.leave_type_id
            JOIN wfo.wfo_holiday_calendar c ON c.holiday_calendar_id = r.holiday_calendar_id
            CROSS JOIN LATERAL generate_series(greatest(r.start_date, p_week_start), least(r.end_date, p_week_start + 6), interval '1 day') g(d)
            WHERE r.organization_id = v_org AND r.employee_id = v_emp AND r.status = 'approved'
              AND r.start_date <= p_week_start + 6 AND r.end_date >= p_week_start
              AND NOT (extract(isodow FROM g.d)::smallint = ANY (c.weekend_days))
              AND NOT EXISTS (SELECT 1 FROM wfo.wfo_holiday h WHERE h.organization_id = v_org AND h.holiday_calendar_id = c.holiday_calendar_id AND h.holiday_date = g.d::date AND h.is_active AND NOT h.is_optional)
        ), '[]'::jsonb),

        -- Approved leave days that could not be written into this week (the sheet was already submitted or approved, or the day was full) and have no leave row yet; and, after a cancel (file 62), the leave rows that stay on a submitted or approved sheet.
        'leave_flags', COALESCE((
            SELECT jsonb_agg(jsonb_build_object('work_date', f.work_date, 'reason', f.reason, 'leave_request_id', f.leave_request_id) ORDER BY f.work_date)
            FROM wfo.wfo_timesheet_leave_flag f
            WHERE f.organization_id = v_org AND f.employee_id = v_emp AND f.week_start = p_week_start
              AND (f.reason LIKE 'CANCEL%' OR NOT EXISTS (SELECT 1 FROM wfo.wfo_timesheet_entry e WHERE e.timesheet_id = v_ts.timesheet_id AND e.row_kind = 'leave' AND e.work_date = f.work_date))
        ), '[]'::jsonb),

        'history', COALESCE((
            SELECT jsonb_agg(jsonb_build_object(
                'event_type',      h.event_type,
                'from_status',     h.from_status,
                'to_status',       h.to_status,
                'revision_number', h.revision_number,
                'reason',          h.reason,
                'occurred_at',     h.occurred_at
            ) ORDER BY h.occurred_at)
            FROM wfo.wfo_timesheet_history h
            WHERE h.timesheet_id = v_ts.timesheet_id
        ), '[]'::jsonb)
    );
END;
$f$;

-- Approval writes the leave usage; reopening reverses it --------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_timesheet_leave_usage() returns trigger
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_d record; v_res record; v_net numeric; v_u record;
begin
  if new.status is not distinct from old.status then return null; end if;
  if new.status = 'approved' and old.status <> 'approved' then
    perform pg_advisory_xact_lock(hashtextextended('wfo.leave:' || new.employee_id::text, 0));
    for v_d in select * from wfo.fn_timesheet_leave_days(new.timesheet_id) d where not d.covered and d.days > 0 order by d.work_date, d.leave_type_name loop
      select coalesce(sum(l.amount), 0) into v_net from wfo.wfo_leave_ledger l
       where l.organization_id = new.organization_id and l.employee_id = new.employee_id and l.leave_type_id = v_d.leave_type_id and l.usage_date = v_d.work_date and l.timesheet_id is not null;
      if v_net < 0 then continue; end if;   -- already deducted by an approval that was not reversed
      begin
        select * into v_res from wfo.fn_leave_resolve_request(new.organization_id, new.employee_id, v_d.leave_type_id, v_d.work_date, v_d.work_date, null, false);
      exception when others then
        if sqlerrm like '%no working days%' then continue; end if;
        raise exception 'This timesheet cannot be approved: % on %: %', v_d.leave_type_name, to_char(v_d.work_date, 'Dy FMDD Mon'), sqlerrm using errcode = '23514';
      end;
      insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_policy_id, timesheet_id, usage_date)
      values (new.organization_id, new.employee_id, v_d.leave_type_id, v_res.o_leave_year, 'USAGE', -v_d.days, v_res.o_leave_policy_id, new.timesheet_id, v_d.work_date);
    end loop;
  elsif old.status = 'approved' then
    perform pg_advisory_xact_lock(hashtextextended('wfo.leave:' || new.employee_id::text, 0));
    for v_u in select l.* from wfo.wfo_leave_ledger l
                where l.timesheet_id = new.timesheet_id and l.entry_type = 'USAGE'
                  and not exists (select 1 from wfo.wfo_leave_ledger r where r.reverses_ledger_entry_id = l.ledger_entry_id) loop
      insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_policy_id, timesheet_id, usage_date, reverses_ledger_entry_id)
      values (v_u.organization_id, v_u.employee_id, v_u.leave_type_id, v_u.leave_year, 'USAGE_REVERSAL', -v_u.amount, v_u.leave_policy_id, v_u.timesheet_id, v_u.usage_date, v_u.ledger_entry_id);
    end loop;
  end if;
  return null;
end
$f$;
revoke all on function wfo.fn_wfo_timesheet_leave_usage() from public, anon, authenticated;
create trigger trg_wfo_timesheet_leave_usage after update of status on wfo.wfo_timesheet for each row execute function wfo.fn_wfo_timesheet_leave_usage();

-- Approved leave lands in the draft sheet ---------------------------------------------------------------------------------------------------------------
create function wfo.fn_timesheet_autofill_leave(p_leave_request_id uuid) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_req wfo.wfo_leave_request; v_cal wfo.wfo_holiday_calendar; v_type text; v_day record; v_ts wfo.wfo_timesheet; v_flags jsonb := '[]'::jsonb;
  v_existing numeric; v_hours numeric; v_dayh numeric; c_max constant numeric := 8; v_reason text;
begin
  select * into v_req from wfo.wfo_leave_request where leave_request_id = p_leave_request_id;
  if not found or v_req.status <> 'approved' then return v_flags; end if;
  select * into v_cal from wfo.wfo_holiday_calendar where holiday_calendar_id = v_req.holiday_calendar_id;
  select lt.leave_type_name into v_type from wfo.wfo_leave_type lt where lt.leave_type_id = v_req.leave_type_id;
  v_dayh := wfo.fn_timesheet_leave_day_hours(v_req.organization_id);
  for v_day in
    select g.d::date as d, (g.d::date - (extract(isodow from g.d)::integer - 1)) as wk
      from generate_series(v_req.start_date, v_req.end_date, interval '1 day') g(d)
     where not (extract(isodow from g.d)::smallint = any (v_cal.weekend_days))
       and not exists (select 1 from wfo.wfo_holiday h where h.organization_id = v_req.organization_id and h.holiday_calendar_id = v_cal.holiday_calendar_id and h.holiday_date = g.d::date and h.is_active and not h.is_optional)
     order by g.d
  loop
    select * into v_ts from wfo.wfo_timesheet t where t.organization_id = v_req.organization_id and t.employee_id = v_req.employee_id and t.week_start = v_day.wk for update;
    if not found then
      insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, status) values (v_req.organization_id, v_req.employee_id, v_day.wk, 'draft') returning * into v_ts;
    end if;
    if v_ts.status not in ('draft', 'rejected') then
      v_reason := case v_ts.status when 'submitted' then 'SHEET_SUBMITTED' else 'SHEET_APPROVED' end;
      insert into wfo.wfo_timesheet_leave_flag (organization_id, employee_id, leave_request_id, week_start, work_date, reason)
      values (v_req.organization_id, v_req.employee_id, v_req.leave_request_id, v_day.wk, v_day.d, v_reason) on conflict do nothing;
      v_flags := v_flags || jsonb_build_array(jsonb_build_object('week_start', v_day.wk, 'work_date', v_day.d, 'reason', v_reason));
      continue;
    end if;
    if exists (select 1 from wfo.wfo_timesheet_entry e where e.timesheet_id = v_ts.timesheet_id and e.row_kind = 'leave' and e.work_date = v_day.d and e.leave_type_id = v_req.leave_type_id) then continue; end if;
    select coalesce(sum(e.hours), 0) into v_existing from wfo.wfo_timesheet_entry e where e.organization_id = v_req.organization_id and e.employee_id = v_req.employee_id and e.work_date = v_day.d;
    v_hours := least(v_dayh, c_max - v_existing);
    if v_hours <= 0 then
      insert into wfo.wfo_timesheet_leave_flag (organization_id, employee_id, leave_request_id, week_start, work_date, reason)
      values (v_req.organization_id, v_req.employee_id, v_req.leave_request_id, v_day.wk, v_day.d, 'DAY_FULL') on conflict do nothing;
      v_flags := v_flags || jsonb_build_array(jsonb_build_object('week_start', v_day.wk, 'work_date', v_day.d, 'reason', 'DAY_FULL'));
      continue;
    end if;
    insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, row_kind, work_date, hours, description, is_billable, leave_type_id, leave_request_id)
    values (v_ts.timesheet_id, v_req.organization_id, v_req.employee_id, null, 'leave', v_day.d, v_hours, 'Approved leave: ' || v_type, false, v_req.leave_type_id, v_req.leave_request_id);
  end loop;
  return v_flags;
end
$f$;
revoke all on function wfo.fn_timesheet_autofill_leave(uuid) from public, anon, authenticated;

-- Reopen ----------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_reopen_my_timesheet(p_week_start date) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_org bigint := admin.fn_caller_organization_id(); v_emp uuid := wfo.fn_current_employee_id(); v_ts wfo.wfo_timesheet;
begin
  if p_week_start is null or extract(isodow from p_week_start) <> 1 then raise exception 'week_start must be a Monday.' using errcode = '22023'; end if;
  if auth.uid() is null or v_org is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then raise exception 'Not authorized to reopen timesheets.' using errcode = '42501'; end if;
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  select * into v_ts from wfo.wfo_timesheet where organization_id = v_org and employee_id = v_emp and week_start = p_week_start for update;
  if not found then raise exception 'There is no timesheet for that week.' using errcode = 'P0002'; end if;
  if v_ts.status not in ('submitted', 'approved') then raise exception 'Only a submitted or approved week can be reopened (this one is %).', v_ts.status using errcode = '55000'; end if;
  if not wfo.fn_timesheet_in_reopen_window(v_org, p_week_start) then raise exception 'Ask HR to reopen this week.' using errcode = '55000', hint = 'outside_window'; end if;
  if wfo.fn_timesheet_pay_period_locked(v_org, p_week_start) then
    raise exception 'This week is in a payroll period that has already been approved, so it can''t be reopened. Ask payroll.' using errcode = '55000', hint = 'pay_period_approved';
  end if;
  update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id;
  return wfo.fn_my_timesheet(p_week_start);
end
$f$;

create function wfo.fn_hr_reopen_timesheet(p_timesheet_id uuid) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare v_org bigint := admin.fn_caller_organization_id(); v_ts wfo.wfo_timesheet; v_e wfo.wfo_employee;
begin
  if auth.uid() is null or v_org is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'APPROVE') then raise exception 'Not authorized to reopen timesheets.' using errcode = '42501'; end if;
  select * into v_ts from wfo.wfo_timesheet where timesheet_id = p_timesheet_id and organization_id = v_org for update;
  if not found then raise exception 'Timesheet not found.' using errcode = 'P0002'; end if;
  select * into v_e from wfo.wfo_employee e where e.organization_id = v_org and e.employee_id = v_ts.employee_id;
  if v_e.auth_user_id is not distinct from auth.uid() or v_ts.employee_id is not distinct from wfo.fn_current_employee_id() then raise exception 'You cannot reopen your own timesheet. Ask another HR admin.' using errcode = '42501'; end if;
  if v_ts.status not in ('submitted', 'approved') then raise exception 'Only a submitted or approved week can be reopened (this one is %).', v_ts.status using errcode = '55000'; end if;
  if wfo.fn_timesheet_pay_period_locked(v_org, v_ts.week_start) then
    raise exception 'This week is in a payroll period that has already been approved, so it can''t be reopened. Ask payroll.' using errcode = '55000', hint = 'pay_period_approved';
  end if;
  update wfo.wfo_timesheet set status = 'draft' where timesheet_id = v_ts.timesheet_id;
  return jsonb_build_object('timesheet_id', v_ts.timesheet_id, 'status', 'draft', 'revision_number', v_ts.revision_number + 1);
end
$f$;

revoke all on function wfo.fn_reopen_my_timesheet(date), wfo.fn_hr_reopen_timesheet(uuid) from public, anon;
grant execute on function wfo.fn_reopen_my_timesheet(date), wfo.fn_hr_reopen_timesheet(uuid) to authenticated, service_role;
revoke all on function wfo.fn_timesheet_leave_day_hours(bigint), wfo.fn_timesheet_days_text(numeric), wfo.fn_timesheet_in_reopen_window(bigint, date, date), wfo.fn_timesheet_pay_period_locked(bigint, date),
  wfo.fn_timesheet_leave_days(uuid), wfo.fn_timesheet_leave_shortfall(uuid) from public, anon, authenticated;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_timesheet_guard()')) is distinct from '64a2c01aee833d4714e6fe69cf48af97' then
    raise exception 'TS_POSTCHECK: wfo.fn_wfo_timesheet_guard() is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)')) is distinct from 'df9011d4a7ae447bb9c4523e35c4e16e' then
    raise exception 'TS_POSTCHECK: wfo.fn_replace_timesheet_entries(uuid,jsonb) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_submit_my_timesheet(date)')) is distinct from '1c5d81f00d01a8a0622115a87b6277cf' then
    raise exception 'TS_POSTCHECK: wfo.fn_submit_my_timesheet(date) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)')) is distinct from '6ef295f79b644ce776d54dea0a9845e7' then
    raise exception 'TS_POSTCHECK: wfo.fn_decide_leave_request(uuid,text,integer,text) is not the text this file installs. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_my_timesheet(date)')) is distinct from 'ad14e2884b88450eb8479019489ce4b7' then
    raise exception 'TS_POSTCHECK: wfo.fn_my_timesheet(date) is not the text this file installs. Rolling back.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_reopen_my_timesheet(date)', 'execute') or has_function_privilege('anon', 'wfo.fn_hr_reopen_timesheet(uuid)', 'execute') then
    raise exception 'TS_POSTCHECK: anon can execute a reopen function. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_timesheet_autofill_leave(uuid)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_timesheet_leave_shortfall(uuid)', 'execute') then
    raise exception 'TS_POSTCHECK: a helper is callable by users. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112272000', 'timesheet_reopen_leave_usage');

commit;

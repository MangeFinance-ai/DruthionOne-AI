-- PROPOSED -- NOT APPLIED. Round 5 (file 73): the foundation of the Workforce reports (docs/WFO-REPORTS.md). APPLY ONLY AFTER THE APP CODE IS DEPLOYED, otherwise six menu entries appear that the app cannot render.
-- Records itself in supabase_migrations.schema_migrations as 20261112285000 (name wfo_reports_foundation). Apply after file 69 (ledger 20261112281000, wfo.fn_caller_is_org_admin). Files 74 to 76 (and 77 to 81) need this file.
-- Return shapes: src/features/wfo/contracts/reports.contracts.ts (Report, ReportKpi, ReportChart, ReportFilterOptions).
--
-- WHAT THIS FILE CREATES (and nothing else)
--   1. Six PAGE interface rows under the existing WFO Reports module (application 5; the module id is READ from the live WFO_RPT_HEADCOUNT row, never typed in):
--        WFO_RPT_ATTRITION 50, WFO_RPT_ATTENDANCE 60, WFO_RPT_COMPENSATION 70, WFO_RPT_RECRUITMENT 80, WFO_RPT_DIVERSITY 90, WFO_RPT_COMPLIANCE 100  (routes /wfo/reports/<name>, component keys wfo.reports.<name>).
--      Organization admins and WFO admins receive every privilege on them (EXPORT included) through the file 24 and 26 triggers; the VERIFY file shows it. Nothing is granted by hand here. Other roles: 73g (hand applied).
--      WFO_RPT_HEADCOUNT (interface 119) is NOT touched: it still carries component key wfo.coming-soon on production (checked 12 Nov); the app decides when that key is repointed.
--   2. wfo.wfo_report_export_log  one row per CSV export (who, which report, which filters, how many rows). Written only by wfo.fn_rpt_log_export. RLS on, no policy, no table grant: nobody reads it through the API.
--   3. wfo.wfo_headcount_snapshot frozen month-end history of the head count. Written only by wfo.fn_rpt_snapshot_ensure (file 74). RLS on, no policy, no table grant.
--      SPEC CHANGE (see the report that came with this file): the spec says "primary key on all key columns" and "the current month's row set". A primary key cannot contain a NULL department or entity, so the key is UNIQUE NULLS NOT DISTINCT
--      (PostgreSQL 15 and later; production runs 17.6). And a row set written in the middle of a month is not a month end, so a row for month M means "the head count at the close of the last day of M", written once, during
--      the next month, from the dates as they stand then, and never changed (insert ... on conflict do nothing). That is the point of a snapshot: a later edit of a hire date or a department move does not rewrite history.
--   4. Five indexes that the report queries use (create index if not exists; employee manager, leave request and leave ledger already have suitable ones in production and are not duplicated).
--   5. Helper functions, all SECURITY DEFINER with a pinned search_path, revoked from public, anon AND authenticated (called only by the public report functions of files 74 to 81):
--        wfo.fn_rpt_begin(p_code)                         the one front door: session, must-change-password, organization, READ on WFO_RPT_<code>, scope ORG or TEAM, caller employee.
--        wfo.fn_rpt_people(org, scope, caller, filters)   the one place that says WHO is in a report: organization isolation, TEAM = direct reports, and the entity / department / location filters.
--        wfo.fn_rpt_period(filters)                       the period and the previous period of equal length.
--        wfo.fn_rpt_group(points, min)                    merges groups under min people into "Other" (hidden when Other is under min too); returns {points, suppressed}.
--        wfo.fn_rpt_current_statuses()                    {active,on_leave,on_notice}.
--      Extra helpers (not in the spec; the other files may use them): wfo.fn_rpt_kpi and wfo.fn_rpt_chart (build one ReportKpi / ReportChart object, so the JSON shape lives in one place), wfo.fn_rpt_working_at (the ONE definition of "on the payroll of the organization at the close of a date"), wfo.fn_rpt_group_people
--      (like fn_rpt_group when the number shown is not the number of people, for example leave days), wfo.fn_rpt_filter_uuid and wfo.fn_rpt_filter_date (filter parsing; a malformed value raises 22023).
--   6. Two public functions, granted to authenticated (not anon):
--        wfo.fn_rpt_filter_options()                      {legal_entities, departments, locations} for the filter bar; READ on any WFO_RPT_* interface.
--        wfo.fn_rpt_log_export(p_code, p_filters, p_rows) needs EXPORT on WFO_RPT_<code>; inserts one log row. The CSV itself is built in the browser from the rows the report already returned.
--
-- DEFINITION OF A HEAD COUNT (wfo.fn_rpt_working_at, used by every report; docs/WFO-REPORTS.md section 4)
--   A person is counted at the CLOSE of date X when: hire date is X or earlier (a MISSING hire date counts as "hired before": production has 5 employees in one organization with none, and hiding them would be worse than not knowing),
--   and either the last working date is AFTER X (the last working day itself is the day they leave: at its close they are gone, so end = start + hires - exits holds), or there is no last working date and the status is one of
--   active, on_leave, on_notice. Suspended, prospective and terminated-without-a-date people are not counted. Status is only known as of today, so history is derived from the two dates.
--
-- SECURITY (every function): organization comes from admin.fn_caller_organization_id() ONLY (there is no organization parameter anywhere); every query is filtered by organization_id; errors: 28000 (no session),
--   42501 (must change password, or no privilege), 22023 (bad argument or malformed filter).
begin;

do $preflight$
declare v_code text; v_t text; v_hd record;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') then raise exception 'RPT_FOUNDATION_DRIFT: ledger row 20261112285000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112281000') then raise exception 'RPT_FOUNDATION_DRIFT: file 69 (ledger 20261112281000) is not applied; apply it first. Nothing was changed.'; end if;
  if not exists (select 1 from admin.application where application_id = 5 and application_code = 'WFO' and status = true) then raise exception 'RPT_FOUNDATION_DRIFT: application_id 5 (WFO) is missing or inactive. Nothing was changed.'; end if;
  select interface_id, module_id, application_id, status, interface_type, parent_interface_id into v_hd from admin.application_interface where interface_code = 'WFO_RPT_HEADCOUNT';
  if not found or v_hd.application_id <> 5 or v_hd.status is not true or v_hd.interface_type <> 'PAGE' or v_hd.module_id is null then
    raise exception 'RPT_FOUNDATION_DRIFT: WFO_RPT_HEADCOUNT is missing, inactive, not a PAGE or not in application 5 (found %). Nothing was changed.', coalesce(v_hd.interface_id::text, 'none'); end if;
  foreach v_code in array array['WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE'] loop
    if exists (select 1 from admin.application_interface where interface_code = v_code) then raise exception 'RPT_FOUNDATION_DRIFT: interface_code % already exists. Nothing was changed.', v_code; end if;
  end loop;
  foreach v_code in array array['/wfo/reports/attrition', '/wfo/reports/attendance', '/wfo/reports/compensation', '/wfo/reports/recruitment', '/wfo/reports/diversity', '/wfo/reports/compliance'] loop
    if exists (select 1 from admin.application_interface where route = v_code) then raise exception 'RPT_FOUNDATION_DRIFT: route % is already used. Nothing was changed.', v_code; end if;
  end loop;
  foreach v_code in array array['wfo.reports.attrition', 'wfo.reports.attendance', 'wfo.reports.compensation', 'wfo.reports.recruitment', 'wfo.reports.diversity', 'wfo.reports.compliance'] loop
    if exists (select 1 from admin.application_interface where component_key = v_code) then raise exception 'RPT_FOUNDATION_DRIFT: component_key % is already used. Nothing was changed.', v_code; end if;
  end loop;
  if exists (select 1 from admin.application_interface where module_id = v_hd.module_id and display_order in (50, 60, 70, 80, 90, 100)) then
    raise exception 'RPT_FOUNDATION_DRIFT: another interface in the Reports module already has display_order 50, 60, 70, 80, 90 or 100. Nothing was changed.'; end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_department', 'wfo.wfo_leave_request', 'wfo.wfo_timesheet', 'wfo.wfo_timesheet_entry', 'wfo.wfo_ats_application', 'mfin.legal_entity', 'admin.organization_location', 'admin.organization'] loop
    if to_regclass(v_t) is null then raise exception 'RPT_FOUNDATION_DRIFT: table % is missing. Nothing was changed.', v_t; end if;
  end loop;
  if to_regclass('wfo.wfo_report_export_log') is not null or to_regclass('wfo.wfo_headcount_snapshot') is not null then raise exception 'RPT_FOUNDATION_DRIFT: an export log or snapshot table already exists. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_caller_is_org_admin(bigint)') is null or to_regprocedure('wfo.fn_current_employee_id()') is null or to_regprocedure('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'RPT_FOUNDATION_DRIFT: a helper function is missing. Nothing was changed.'; end if;
  if exists (select 1 from pg_proc where pronamespace = 'wfo'::regnamespace and proname like 'fn\_rpt\_%') then raise exception 'RPT_FOUNDATION_DRIFT: a wfo.fn_rpt_* function already exists. Nothing was changed.'; end if;
end $preflight$;

-- 1. Interface rows. The module comes from the live WFO_RPT_HEADCOUNT row. Parent null, like the four report rows already there.
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, interface_type, route, component_key, is_navigable, display_order)
select 5, h.module_id, null, v.code, v.name, v.descr, true, 'PAGE', v.route, v.ckey, true, v.ord
  from admin.application_interface h
  cross join (values ('WFO_RPT_ATTRITION', 'Attrition and retention', 'Report: who left, how fast and where people are lost.', '/wfo/reports/attrition', 'wfo.reports.attrition', 50),
                     ('WFO_RPT_ATTENDANCE', 'Attendance and leave', 'Report: absence, leave taken and owed, pending requests.', '/wfo/reports/attendance', 'wfo.reports.attendance', 60),
                     ('WFO_RPT_COMPENSATION', 'Compensation and benefits', 'Report: pay by department, labor cost, pay against band and benefits, per currency.', '/wfo/reports/compensation', 'wfo.reports.compensation', 70),
                     ('WFO_RPT_RECRUITMENT', 'Recruitment', 'Report: open positions, hiring funnel, offers and time to hire.', '/wfo/reports/recruitment', 'wfo.reports.recruitment', 80),
                     ('WFO_RPT_DIVERSITY', 'Diversity and demographics', 'Report: gender, age, nationality and location. Small groups are hidden.', '/wfo/reports/diversity', 'wfo.reports.diversity', 90),
                     ('WFO_RPT_COMPLIANCE', 'Compliance', 'Report: documents, certifications, onboarding tasks and setup.', '/wfo/reports/compliance', 'wfo.reports.compliance', 100)) v (code, name, descr, route, ckey, ord)
 where h.interface_code = 'WFO_RPT_HEADCOUNT';

-- 2. Export log.
create table wfo.wfo_report_export_log (
  export_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete restrict,
  report_code text not null check (report_code in ('HEADCOUNT', 'ATTRITION', 'ATTENDANCE', 'COMPENSATION', 'RECRUITMENT', 'DIVERSITY', 'COMPLIANCE')),
  filters jsonb not null default '{}'::jsonb,
  row_count integer not null check (row_count >= 0),
  exported_by uuid not null,
  exported_at timestamptz not null default now()
);
create index ix_wfo_report_export_log_org on wfo.wfo_report_export_log (organization_id, exported_at desc);
alter table wfo.wfo_report_export_log enable row level security;
revoke all on table wfo.wfo_report_export_log from public, anon, authenticated;

-- 3. Snapshot (see the header for why the key is NULLS NOT DISTINCT and what a row means).
create table wfo.wfo_headcount_snapshot (
  organization_id bigint not null references admin.organization (organization_id) on delete restrict,
  snapshot_month date not null check (extract(day from snapshot_month) = 1),
  department_id uuid,
  legal_entity_id uuid,
  headcount integer not null check (headcount >= 0),
  hires integer not null default 0 check (hires >= 0),
  exits integer not null default 0 check (exits >= 0),
  created_at timestamptz not null default now(),
  constraint wfo_headcount_snapshot_key unique nulls not distinct (organization_id, snapshot_month, department_id, legal_entity_id)
);
alter table wfo.wfo_headcount_snapshot enable row level security;
revoke all on table wfo.wfo_headcount_snapshot from public, anon, authenticated;

-- 4. Indexes the report queries use. Not created: employee manager (wfo_employee_manager_idx exists), leave request (wfo_leave_request_queue_idx on organization, status, start_date exists), leave ledger (balance index exists).
create index if not exists ix_wfo_employee_org_dept_status on wfo.wfo_employee (organization_id, department_id, employment_status);
create index if not exists ix_wfo_employee_org_hire on wfo.wfo_employee (organization_id, hire_date);
create index if not exists ix_wfo_employee_org_last_working on wfo.wfo_employee (organization_id, last_working_date);
create index if not exists ix_wfo_timesheet_org_week_status on wfo.wfo_timesheet (organization_id, week_start, status);
create index if not exists ix_wfo_timesheet_entry_org_date on wfo.wfo_timesheet_entry (organization_id, work_date);
create index if not exists ix_wfo_ats_application_org_applied on wfo.wfo_ats_application (organization_id, applied_at);

-- 5. Helpers.
create function wfo.fn_rpt_current_statuses() returns text[]
language sql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select array['active', 'on_leave', 'on_notice']::text[]
$f$;

create function wfo.fn_rpt_working_at(p_hire date, p_last date, p_status text, p_at date) returns boolean
language sql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select coalesce((p_hire is null or p_hire <= p_at)
                  and (p_last > p_at or (p_last is null and p_status = any (wfo.fn_rpt_current_statuses()))), false)
$f$;

create function wfo.fn_rpt_filter_uuid(p_filters jsonb, p_key text) returns uuid
language plpgsql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_val text;
begin
  if p_filters is null or jsonb_typeof(p_filters) = 'null' then return null; end if;
  if jsonb_typeof(p_filters) <> 'object' then raise exception 'filters must be a JSON object.' using errcode = '22023'; end if;
  if not (p_filters ? p_key) or jsonb_typeof(p_filters -> p_key) = 'null' then return null; end if;
  if jsonb_typeof(p_filters -> p_key) <> 'string' then raise exception 'filter % must be a text value.', p_key using errcode = '22023'; end if;
  v_val := btrim(p_filters ->> p_key);
  if v_val = '' then return null; end if;
  begin
    return v_val::uuid;
  exception when sqlstate '22P02' then
    raise exception 'filter % is not a valid id.', p_key using errcode = '22023';
  end;
end
$f$;

create function wfo.fn_rpt_filter_date(p_filters jsonb, p_key text) returns date
language plpgsql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_val text;
begin
  if p_filters is null or jsonb_typeof(p_filters) = 'null' then return null; end if;
  if jsonb_typeof(p_filters) <> 'object' then raise exception 'filters must be a JSON object.' using errcode = '22023'; end if;
  if not (p_filters ? p_key) or jsonb_typeof(p_filters -> p_key) = 'null' then return null; end if;
  if jsonb_typeof(p_filters -> p_key) <> 'string' then raise exception 'filter % must be a date (YYYY-MM-DD).', p_key using errcode = '22023'; end if;
  v_val := btrim(p_filters ->> p_key);
  if v_val = '' then return null; end if;
  if v_val !~ '^\d{4}-\d{2}-\d{2}$' then raise exception 'filter % must be a date (YYYY-MM-DD).', p_key using errcode = '22023'; end if;
  begin
    return v_val::date;
  exception when sqlstate '22007' or sqlstate '22008' then
    raise exception 'filter % is not a valid date.', p_key using errcode = '22023';
  end;
end
$f$;

create function wfo.fn_rpt_begin(p_code text) returns table (org bigint, scope text, caller_employee_id uuid)
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_code text := upper(btrim(coalesce(p_code, ''))); v_org bigint; v_scope text; v_emp uuid;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  if v_code not in ('HEADCOUNT', 'ATTRITION', 'ATTENDANCE', 'COMPENSATION', 'RECRUITMENT', 'DIVERSITY', 'COMPLIANCE') then raise exception 'Unknown report code.' using errcode = '22023'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_RPT_' || v_code], 'READ') then raise exception 'Not authorized to view this report.' using errcode = '42501'; end if;
  v_emp := wfo.fn_current_employee_id();
  -- ORG = everyone in the organization: an organization admin, or anyone who may read the HR employee directory. Everyone else (an HR manager) sees direct reports only.
  if wfo.fn_caller_is_org_admin(v_org) or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE'], 'READ') then v_scope := 'ORG'; else v_scope := 'TEAM'; end if;
  return query select v_org, v_scope, v_emp;
end
$f$;

create function wfo.fn_rpt_people(p_org bigint, p_scope text, p_caller uuid, p_filters jsonb) returns table (employee_id uuid)
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_le uuid := wfo.fn_rpt_filter_uuid(p_filters, 'legal_entity_id'); v_dep uuid := wfo.fn_rpt_filter_uuid(p_filters, 'department_id'); v_loc uuid := wfo.fn_rpt_filter_uuid(p_filters, 'work_location_id');
begin
  -- Fail closed: any scope other than the two known ones returns nobody.
  return query
    select e.employee_id from wfo.wfo_employee e
     where e.organization_id = p_org
       and (p_scope = 'ORG' or (p_scope = 'TEAM' and p_caller is not null and e.manager_employee_id = p_caller))
       and (v_le is null or e.legal_entity_uuid = v_le)
       and (v_dep is null or e.department_id = v_dep)
       and (v_loc is null or e.work_location_id = v_loc);
end
$f$;

create function wfo.fn_rpt_period(p_filters jsonb) returns table (d_from date, d_to date, p_from date, p_to date)
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_org bigint := admin.fn_caller_organization_id(); v_today date; v_from date; v_to date;
begin
  v_today := case when v_org is null then current_date else wfo.fn_timesheet_local_date(v_org, now()) end;
  v_to := coalesce(wfo.fn_rpt_filter_date(p_filters, 'to'), v_today);
  v_from := coalesce(wfo.fn_rpt_filter_date(p_filters, 'from'), (v_to - interval '12 months')::date + 1);
  if v_from > v_to then raise exception 'from must not be after to.' using errcode = '22023'; end if;
  if v_to - v_from > 1830 then raise exception 'The period cannot be longer than five years.' using errcode = '22023'; end if;
  -- previous period: the same number of days, ending the day before this one starts
  return query select v_from, v_to, v_from - (v_to - v_from) - 1, v_from - 1;
end
$f$;

create function wfo.fn_rpt_group(p_points jsonb, p_min integer default 5) returns jsonb
language plpgsql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_min integer := greatest(coalesce(p_min, 5), 1); v_keep jsonb; v_small numeric; v_pts jsonb;
begin
  if p_points is null or jsonb_typeof(p_points) <> 'array' then return jsonb_build_object('points', '[]'::jsonb, 'suppressed', 0); end if;
  -- value is a head count. A group of 0 is dropped (nobody is affected); a group of 1 to min-1 is merged into "Other"; Other is shown only when it reaches min itself.
  select coalesce(jsonb_agg(x.j order by x.ord) filter (where x.v >= v_min), '[]'::jsonb), coalesce(sum(x.v) filter (where x.v < v_min), 0)
    into v_keep, v_small
    from (select t.ord, t.j, (t.j ->> 'value')::numeric as v from jsonb_array_elements(p_points) with ordinality t (j, ord) where (t.j ->> 'value')::numeric > 0) x;
  v_pts := v_keep;
  if v_small >= v_min then v_pts := v_pts || jsonb_build_array(jsonb_build_object('label', 'Other', 'key', null, 'value', v_small)); end if;
  return jsonb_build_object('points', v_pts, 'suppressed', v_small::integer);
end
$f$;

-- Same rule when the number shown is not the number of people (leave days, request counts): each point carries "people" (distinct people behind it) and "value" (what is drawn).
-- ponytail: the people of the merged "Other" is the SUM of its groups' people, so a person in two merged groups counts twice and Other can be shown with fewer than min distinct people; exact distinct counts need the caller's rows.
create function wfo.fn_rpt_group_people(p_points jsonb, p_min integer default 5) returns jsonb
language plpgsql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_min integer := greatest(coalesce(p_min, 5), 1); v_keep jsonb; v_small_people numeric; v_small_value numeric; v_pts jsonb;
begin
  if p_points is null or jsonb_typeof(p_points) <> 'array' then return jsonb_build_object('points', '[]'::jsonb, 'suppressed', 0); end if;
  select coalesce(jsonb_agg(jsonb_build_object('label', x.j ->> 'label', 'key', x.j -> 'key', 'value', x.val) order by x.ord) filter (where x.ppl >= v_min), '[]'::jsonb),
         coalesce(sum(x.ppl) filter (where x.ppl < v_min), 0), coalesce(sum(x.val) filter (where x.ppl < v_min), 0)
    into v_keep, v_small_people, v_small_value
    from (select t.ord, t.j, (t.j ->> 'value')::numeric as val, (t.j ->> 'people')::numeric as ppl from jsonb_array_elements(p_points) with ordinality t (j, ord) where (t.j ->> 'people')::numeric > 0) x;
  v_pts := v_keep;
  if v_small_people >= v_min then v_pts := v_pts || jsonb_build_array(jsonb_build_object('label', 'Other', 'key', null, 'value', v_small_value)); end if;
  return jsonb_build_object('points', v_pts, 'suppressed', v_small_people::integer);
end
$f$;

-- Builders for the two JSON shapes every report returns (contract: ReportKpi and ReportChart). One place, so the shape cannot drift between the reports.
create function wfo.fn_rpt_kpi(p_key text, p_label text, p_value numeric, p_unit text, p_previous numeric default null, p_hint text default null, p_unavailable text default null, p_drill text default null) returns jsonb
language sql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select jsonb_strip_nulls(jsonb_build_object('key', p_key, 'label', p_label, 'unit', p_unit, 'previous', p_previous, 'hint', p_hint, 'unavailable', p_unavailable, 'drill', p_drill))
         || jsonb_build_object('value', p_value)  -- value stays in the object as an explicit null: "not computable", shown as a dash
$f$;

create function wfo.fn_rpt_chart(p_id text, p_title text, p_kind text, p_unit text, p_series jsonb, p_field text default null, p_missing_count integer default null, p_missing_of integer default null,
                                 p_suppressed integer default 0, p_dimension text default null, p_note text default null) returns jsonb
language sql immutable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
  select jsonb_strip_nulls(jsonb_build_object('id', p_id, 'title', p_title, 'kind', p_kind, 'unit', p_unit, 'series', coalesce(p_series, '[]'::jsonb), 'suppressed', coalesce(p_suppressed, 0), 'dimension', p_dimension, 'note', p_note,
           'missing', case when p_field is null then null else jsonb_build_object('count', coalesce(p_missing_count, 0), 'of', coalesce(p_missing_of, 0), 'field', p_field) end))
$f$;

revoke all on function wfo.fn_rpt_current_statuses(), wfo.fn_rpt_working_at(date, date, text, date), wfo.fn_rpt_filter_uuid(jsonb, text), wfo.fn_rpt_filter_date(jsonb, text), wfo.fn_rpt_begin(text),
  wfo.fn_rpt_people(bigint, text, uuid, jsonb), wfo.fn_rpt_period(jsonb), wfo.fn_rpt_group(jsonb, integer), wfo.fn_rpt_group_people(jsonb, integer),
  wfo.fn_rpt_kpi(text, text, numeric, text, numeric, text, text, text), wfo.fn_rpt_chart(text, text, text, text, jsonb, text, integer, integer, integer, text, text) from public, anon, authenticated;

-- 6. Public functions.
create function wfo.fn_rpt_filter_options() returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_RPT_HEADCOUNT', 'WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE'], 'READ') then
    raise exception 'Not authorized to view reports.' using errcode = '42501'; end if;
  return jsonb_build_object(
    'legal_entities', coalesce((select jsonb_agg(jsonb_build_object('id', le.id, 'name', le.legal_name) order by le.legal_name) from mfin.legal_entity le where le.organization_id = v_org and upper(le.status) = 'ACTIVE'), '[]'::jsonb),
    'departments', coalesce((select jsonb_agg(jsonb_build_object('id', d.department_id, 'name', d.department_name) order by d.department_name) from wfo.wfo_department d where d.organization_id = v_org and d.status), '[]'::jsonb),
    'locations', coalesce((select jsonb_agg(jsonb_build_object('id', l.id, 'name', l.location_name) order by l.location_name) from admin.organization_location l where l.organization_id = v_org and upper(l.status) = 'ACTIVE'), '[]'::jsonb));
end
$f$;

create function wfo.fn_rpt_log_export(p_code text, p_filters jsonb, p_rows integer) returns void
language plpgsql volatile security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'mfin', 'pg_temp' as $f$
declare v_code text := upper(btrim(coalesce(p_code, ''))); v_org bigint; v_keep jsonb := '{}'::jsonb; v_k text;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  if v_code not in ('HEADCOUNT', 'ATTRITION', 'ATTENDANCE', 'COMPENSATION', 'RECRUITMENT', 'DIVERSITY', 'COMPLIANCE') then raise exception 'Unknown report code.' using errcode = '22023'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_RPT_' || v_code], 'EXPORT') then raise exception 'Not authorized to export this report.' using errcode = '42501'; end if;
  -- Keep only the five known filter keys (validated by the same parsers the reports use), so the log cannot be used to store arbitrary text.
  foreach v_k in array array['legal_entity_id', 'department_id', 'work_location_id'] loop
    if wfo.fn_rpt_filter_uuid(p_filters, v_k) is not null then v_keep := v_keep || jsonb_build_object(v_k, wfo.fn_rpt_filter_uuid(p_filters, v_k)); end if;
  end loop;
  foreach v_k in array array['from', 'to'] loop
    if wfo.fn_rpt_filter_date(p_filters, v_k) is not null then v_keep := v_keep || jsonb_build_object(v_k, wfo.fn_rpt_filter_date(p_filters, v_k)); end if;
  end loop;
  insert into wfo.wfo_report_export_log (organization_id, report_code, filters, row_count, exported_by) values (v_org, v_code, v_keep, greatest(coalesce(p_rows, 0), 0), auth.uid());
end
$f$;

revoke all on function wfo.fn_rpt_filter_options(), wfo.fn_rpt_log_export(text, jsonb, integer) from public, anon;
grant execute on function wfo.fn_rpt_filter_options(), wfo.fn_rpt_log_export(text, jsonb, integer) to authenticated, service_role;

do $postcheck$
declare v_sig text;
begin
  if (select count(*) from admin.application_interface i join admin.application_interface h on h.interface_code = 'WFO_RPT_HEADCOUNT' and h.module_id = i.module_id
       where i.interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE')
         and i.application_id = 5 and i.interface_type = 'PAGE' and i.status and i.is_navigable and i.route is not null and i.component_key is not null) <> 6 then
    raise exception 'RPT_FOUNDATION_POSTCHECK: the six report interfaces are not all active PAGE rows in the Reports module. Rolling back.'; end if;
  foreach v_sig in array array['wfo.fn_rpt_current_statuses()', 'wfo.fn_rpt_working_at(date,date,text,date)', 'wfo.fn_rpt_filter_uuid(jsonb,text)', 'wfo.fn_rpt_filter_date(jsonb,text)', 'wfo.fn_rpt_begin(text)',
                               'wfo.fn_rpt_people(bigint,text,uuid,jsonb)', 'wfo.fn_rpt_period(jsonb)', 'wfo.fn_rpt_group(jsonb,integer)', 'wfo.fn_rpt_group_people(jsonb,integer)',
                               'wfo.fn_rpt_kpi(text,text,numeric,text,numeric,text,text,text)', 'wfo.fn_rpt_chart(text,text,text,text,jsonb,text,integer,integer,integer,text,text)'] loop
    if has_function_privilege('anon', v_sig, 'execute') or has_function_privilege('authenticated', v_sig, 'execute') then raise exception 'RPT_FOUNDATION_POSTCHECK: helper % is callable by users. Rolling back.', v_sig; end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_sig)) then raise exception 'RPT_FOUNDATION_POSTCHECK: helper % is not security definer. Rolling back.', v_sig; end if;
  end loop;
  foreach v_sig in array array['wfo.fn_rpt_filter_options()', 'wfo.fn_rpt_log_export(text,jsonb,integer)'] loop
    if has_function_privilege('anon', v_sig, 'execute') or not has_function_privilege('authenticated', v_sig, 'execute') then raise exception 'RPT_FOUNDATION_POSTCHECK: % does not have the intended ACL. Rolling back.', v_sig; end if;
  end loop;
  if has_table_privilege('anon', 'wfo.wfo_report_export_log', 'select') or has_table_privilege('authenticated', 'wfo.wfo_report_export_log', 'select')
     or has_table_privilege('anon', 'wfo.wfo_headcount_snapshot', 'select') or has_table_privilege('authenticated', 'wfo.wfo_headcount_snapshot', 'select') then
    raise exception 'RPT_FOUNDATION_POSTCHECK: a report table is readable through the API. Rolling back.'; end if;
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_report_export_log'::regclass) or not (select relrowsecurity from pg_class where oid = 'wfo.wfo_headcount_snapshot'::regclass) then
    raise exception 'RPT_FOUNDATION_POSTCHECK: row level security is off on a report table. Rolling back.'; end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112285000', 'wfo_reports_foundation');
commit;

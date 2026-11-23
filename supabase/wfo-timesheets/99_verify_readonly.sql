-- WFO timesheets read-only verification. Every statement is a SELECT and works before AND after 01.

-- 1. Objects.
select t.name, to_regclass('wfo.' || t.name) is not null as installed
from unnest(array['wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history']) as t(name);

-- 2. wfo_timesheet columns. After 01: + submitted_by, decided_by, rejection_reason, revision_number; decision_note gone.
select column_name, data_type, is_nullable from information_schema.columns
where table_schema = 'wfo' and table_name = 'wfo_timesheet' order by ordinal_position;

-- 3. Constraints on the three tables.
select conrelid::regclass as tbl, conname, pg_get_constraintdef(oid) as def from pg_constraint
where conrelid = any (array[to_regclass('wfo.wfo_timesheet'), to_regclass('wfo.wfo_timesheet_entry'), to_regclass('wfo.wfo_timesheet_history')]::regclass[])
  and contype in ('c','u')
order by 1, 2;

-- 4. Triggers.
select tgrelid::regclass as tbl, tgname from pg_trigger
where tgrelid = any (array[to_regclass('wfo.wfo_timesheet'), to_regclass('wfo.wfo_timesheet_entry'), to_regclass('wfo.wfo_timesheet_history')]::regclass[])
  and not tgisinternal order by 1, 2;

-- 5. Functions: SECURITY DEFINER, executable by authenticated, never by anon.
select p.proname, p.prosecdef as security_definer, has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_exec,
       has_function_privilege('anon', p.oid, 'EXECUTE') as anon_exec
from pg_proc p where p.pronamespace = 'wfo'::regnamespace
  and p.proname in ('fn_my_timesheet','fn_save_my_timesheet','fn_submit_my_timesheet','fn_team_timesheets','fn_review_timesheet') order by 1;

-- 6. RLS and policies. After 01: RLS on for all three, both restrictive guards on entry/history, *_self_select and *_hr_select on all three, *_rpt_select on all three (non-draft only),
--    and NO insert/update/delete policy on wfo_timesheet.
select c.relname, c.relrowsecurity from pg_class c
where c.relnamespace = 'wfo'::regnamespace and c.relname in ('wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history') order by 1;
select tablename, policyname, cmd, permissive from pg_policies
where schemaname = 'wfo' and tablename in ('wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history') order by 1, 2;

-- 7. Grants: clients must not write. Expect SELECT only for authenticated (before 01 wfo_timesheet also shows DELETE, INSERT, UPDATE).
select table_name, privilege_type from information_schema.role_table_grants
where grantee = 'authenticated' and table_schema = 'wfo' and table_name in ('wfo_timesheet','wfo_timesheet_entry','wfo_timesheet_history')
order by 1, 2;

-- 8. Interfaces and the privilege vocabulary. APPROVE must exist before 01. No role should hold privileges on these until granted by hand.
select i.interface_code, i.module_id, i.interface_type, i.route, i.component_key, i.is_navigable, i.status,
       (select count(*) from admin.role_interface_privilege r where r.interface_id = i.interface_id) as role_privilege_rows
from admin.application_interface i
where i.interface_code in ('WFO_MY_TIMESHEET','WFO_TEAM_TIMESHEET','WFO_HR_TIMESHEET','WFO_RPT_TIMESHEET') order by 1;
select privilege_code from admin.privilege order by 1;   -- expect APPROVE after 00

-- 9. Data invariants (all expect 0; 'not installed' before 01).
select
  case when to_regclass('wfo.wfo_timesheet_entry') is null then 'not installed' else (xpath('/row/c/text()', query_to_xml(
    'select count(*) as c from wfo.wfo_timesheet_entry e join wfo.wfo_timesheet t on t.timesheet_id = e.timesheet_id where e.work_date < t.week_start or e.work_date > t.week_start + 6', false, true, '')))[1]::text end as entries_outside_week,
  case when to_regclass('wfo.wfo_timesheet_entry') is null then 'not installed' else (xpath('/row/c/text()', query_to_xml(
    'select count(*) as c from (select 1 from wfo.wfo_timesheet_entry group by organization_id, employee_id, work_date having sum(hours) > 24) x', false, true, '')))[1]::text end as days_over_24h,
  case when to_regclass('wfo.wfo_timesheet_entry') is null then 'not installed' else (xpath('/row/c/text()', query_to_xml(
    'select count(*) as c from wfo.wfo_timesheet t where t.status in (''draft'',''rejected'') and t.total_hours <> coalesce((select sum(hours) from wfo.wfo_timesheet_entry e where e.timesheet_id = t.timesheet_id), 0)', false, true, '')))[1]::text end as editable_total_mismatch,
  case when to_regclass('wfo.wfo_timesheet_entry') is null then 'not installed' else (xpath('/row/c/text()', query_to_xml(
    'select count(*) as c from wfo.wfo_timesheet_entry e where not exists (select 1 from wfo.wfo_employee_project ep where ep.organization_id = e.organization_id and ep.employee_id = e.employee_id and ep.project_id = e.project_id and ep.status <> ''cancelled'' and ep.start_date <= e.work_date and (ep.end_date is null or ep.end_date >= e.work_date))', false, true, '')))[1]::text end as entries_without_assignment;

-- 10. Row counts.
select (select count(*) from wfo.wfo_timesheet) as timesheets,
  case when to_regclass('wfo.wfo_timesheet_entry') is null then null else (xpath('/row/c/text()', query_to_xml('select count(*) as c from wfo.wfo_timesheet_entry', false, true, '')))[1]::text::bigint end as entries,
  case when to_regclass('wfo.wfo_timesheet_history') is null then null else (xpath('/row/c/text()', query_to_xml('select count(*) as c from wfo.wfo_timesheet_history', false, true, '')))[1]::text::bigint end as history_rows;

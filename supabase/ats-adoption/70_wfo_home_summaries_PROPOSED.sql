-- PROPOSED -- NOT APPLIED. Round 5 (file 70): the four Workforce home-summary functions the app calls and production lacks (404).
-- Records itself in supabase_migrations.schema_migrations as 20261112282000 (name wfo_home_summaries). Creates four functions and nothing else. Return shapes: src/features/wfo/contracts/home.contracts.ts.
--   wfo.fn_my_home_summary()        WFO_MY_TIMESHEET READ.   expected_hours / due_at are NULL and overdue false: there is no work-schedule or timesheet-policy table in production to read them from (checked 11 Nov).
--                                   actual_hours = this week's timesheet total; recent_weeks = the last 6 weeks that have a sheet (week_start, status, hours).
--   wfo.fn_team_home_summary()      WFO_TEAM_OVERVIEW READ.  Direct reports = wfo_employee.manager_employee_id = the caller. awaiting_approval = their submitted sheets; missing_last_week = reports with no submitted or approved sheet
--                                   for last week; out_today = reports with approved leave covering today; open_exceptions = 0 (there is no exceptions table).
--   wfo.fn_hr_home_summary()        WFO_HR_TIMESHEET READ.   override_queue = 0, late_submissions = 0, exceptions_by_type = [] (no override, exception or deadline table exists; shown honestly as zero, not guessed).
--                                   leave_setup = active leave types, active employees with no leave policy in force, whether an active holiday calendar exists.
--   wfo.fn_org_admin_home_summary() organization admin only (wfo.fn_caller_is_org_admin, file 69). workforce_setup = checklist (legal entity, leave type, holiday calendar, work location, project), each complete when one active row exists;
--                                   month_end_readiness = draft payroll runs, submitted timesheets, active employees without an active bank account or tax profile (ready when 0); projects_without_assignees = projects not cancelled with no active assignment.
-- ACL: authenticated yes, anon no. SECURITY DEFINER, the caller's ACTIVE organization only. Errors: 28000 (session), 42501 (privilege), P0002 (no employee record).
begin;

do $preflight$
declare v_t text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112282000') then raise exception 'HOME_DRIFT: ledger row 20261112282000 already exists; this file is already applied. Nothing was changed.'; end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112281000') then raise exception 'HOME_DRIFT: file 69 (ledger 20261112281000) is not applied; apply it first. Nothing was changed.'; end if;
  if to_regprocedure('wfo.fn_my_home_summary()') is not null or to_regprocedure('wfo.fn_team_home_summary()') is not null or to_regprocedure('wfo.fn_hr_home_summary()') is not null or to_regprocedure('wfo.fn_org_admin_home_summary()') is not null then
    raise exception 'HOME_DRIFT: one of the functions already exists. Nothing was changed.'; end if;
  foreach v_t in array array['wfo.wfo_timesheet', 'wfo.wfo_employee', 'wfo.wfo_leave_request', 'wfo.wfo_leave_type', 'wfo.wfo_leave_policy', 'wfo.wfo_holiday_calendar', 'wfo.wfo_employee_project', 'wfo.wfo_payroll_run',
                              'wfo.wfo_employee_bank_account', 'wfo.wfo_employee_tax_profile', 'mfin.legal_entity', 'mfin.project', 'admin.organization_location'] loop
    if to_regclass(v_t) is null then raise exception 'HOME_DRIFT: table % is missing. Nothing was changed.', v_t; end if;
  end loop;
  if to_regprocedure('wfo.fn_caller_is_org_admin(bigint)') is null or to_regprocedure('wfo.fn_current_employee_id()') is null or to_regprocedure('wfo.fn_timesheet_local_date(bigint,timestamp with time zone)') is null then
    raise exception 'HOME_DRIFT: a helper function is missing. Nothing was changed.'; end if;
end $preflight$;

create function wfo.fn_my_home_summary() returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
declare v_org bigint; v_emp uuid; v_wk date; v_actual numeric;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'READ') then raise exception 'Not authorized to view your timesheet summary.' using errcode = '42501'; end if;
  v_emp := wfo.fn_current_employee_id();
  if v_emp is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  v_wk := wfo.fn_timesheet_local_date(v_org, now()); v_wk := v_wk - (extract(isodow from v_wk)::integer - 1);
  select coalesce(sum(t.total_hours), 0) into v_actual from wfo.wfo_timesheet t where t.organization_id = v_org and t.employee_id = v_emp and t.week_start = v_wk;
  return jsonb_build_object('expected_hours', null, 'actual_hours', v_actual, 'due_at', null, 'overdue', false,
    'recent_weeks', coalesce((select jsonb_agg(jsonb_build_object('week_start', r.week_start, 'status', r.status, 'hours', r.total_hours) order by r.week_start desc)
                                from (select t.week_start, t.status, t.total_hours from wfo.wfo_timesheet t where t.organization_id = v_org and t.employee_id = v_emp order by t.week_start desc limit 6) r), '[]'::jsonb));
end
$f$;

create function wfo.fn_team_home_summary() returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
declare v_org bigint; v_me uuid; v_today date; v_last date;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_TEAM_OVERVIEW'], 'READ') then raise exception 'Not authorized to view the team summary.' using errcode = '42501'; end if;
  v_me := wfo.fn_current_employee_id();
  if v_me is null then raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002'; end if;
  v_today := wfo.fn_timesheet_local_date(v_org, now()); v_last := v_today - (extract(isodow from v_today)::integer - 1) - 7;
  return jsonb_build_object(
    'awaiting_approval', (select count(*) from wfo.wfo_timesheet t join wfo.wfo_employee e on e.employee_id = t.employee_id where t.organization_id = v_org and t.status = 'submitted' and e.manager_employee_id = v_me),
    'missing_last_week', (select count(*) from wfo.wfo_employee e where e.organization_id = v_org and e.manager_employee_id = v_me and e.employment_status in ('active', 'on_leave', 'on_notice')
                             and not exists (select 1 from wfo.wfo_timesheet t where t.employee_id = e.employee_id and t.week_start = v_last and t.status in ('submitted', 'approved'))),
    'open_exceptions', 0,
    'out_today', (select count(distinct r.employee_id) from wfo.wfo_leave_request r join wfo.wfo_employee e on e.employee_id = r.employee_id
                   where r.organization_id = v_org and r.status = 'approved' and e.manager_employee_id = v_me and v_today between r.start_date and r.end_date));
end
$f$;

create function wfo.fn_hr_home_summary() returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'admin', 'pg_temp' as $f$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_TIMESHEET'], 'READ') then raise exception 'Not authorized to view the HR summary.' using errcode = '42501'; end if;
  return jsonb_build_object('override_queue', 0, 'late_submissions', 0, 'exceptions_by_type', '[]'::jsonb,
    'leave_setup', jsonb_build_object(
      'leave_types', (select count(*) from wfo.wfo_leave_type t where t.organization_id = v_org and t.is_active),
      'employees_without_grants', (select count(*) from wfo.wfo_employee e where e.organization_id = v_org and e.employment_status in ('active', 'on_leave', 'on_notice')
                                      and not exists (select 1 from wfo.fn_leave_balance_rows(v_org, extract(year from current_date)::integer, e.employee_id) b where b.has_policy)),
      'holiday_calendar_ready', exists (select 1 from wfo.wfo_holiday_calendar c where c.organization_id = v_org and c.is_active)));
end
$f$;

create function wfo.fn_org_admin_home_summary() returns jsonb
language plpgsql stable security definer set search_path to 'pg_catalog', 'wfo', 'mfin', 'admin', 'pg_temp' as $f$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'No active session.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not wfo.fn_caller_is_org_admin(v_org) then raise exception 'Only an organization administrator can view this summary.' using errcode = '42501'; end if;
  return jsonb_build_object(
    'workforce_setup', jsonb_build_array(
      jsonb_build_object('item', 'Legal entity', 'complete', exists (select 1 from mfin.legal_entity le where le.organization_id = v_org and upper(le.status) = 'ACTIVE')),
      jsonb_build_object('item', 'Leave type', 'complete', exists (select 1 from wfo.wfo_leave_type t where t.organization_id = v_org and t.is_active)),
      jsonb_build_object('item', 'Holiday calendar', 'complete', exists (select 1 from wfo.wfo_holiday_calendar c where c.organization_id = v_org and c.is_active)),
      jsonb_build_object('item', 'Work location', 'complete', exists (select 1 from admin.organization_location l where l.organization_id = v_org and upper(l.status) = 'ACTIVE')),
      jsonb_build_object('item', 'Project', 'complete', exists (select 1 from mfin.project p where p.organization_id = v_org and p.lifecycle_status_code <> 'CANCELLED'))),
    'month_end_readiness', jsonb_build_array(
      jsonb_build_object('item', 'No draft payroll runs', 'ready', not exists (select 1 from wfo.wfo_payroll_run r where r.organization_id = v_org and r.status = 'draft')),
      jsonb_build_object('item', 'No timesheets waiting for approval', 'ready', not exists (select 1 from wfo.wfo_timesheet t where t.organization_id = v_org and t.status = 'submitted')),
      jsonb_build_object('item', 'Every active employee has a bank account', 'ready', not exists (select 1 from wfo.wfo_employee e where e.organization_id = v_org and e.employment_status = 'active'
                                                                                                 and not exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = e.employee_id and b.status))),
      jsonb_build_object('item', 'Every active employee has a tax profile', 'ready', not exists (select 1 from wfo.wfo_employee e where e.organization_id = v_org and e.employment_status = 'active'
                                                                                               and not exists (select 1 from wfo.wfo_employee_tax_profile x where x.employee_id = e.employee_id and x.status)))),
    'projects_without_assignees', (select count(*) from mfin.project p where p.organization_id = v_org and p.lifecycle_status_code <> 'CANCELLED'
                                      and not exists (select 1 from wfo.wfo_employee_project a where a.project_id = p.id and a.status <> 'cancelled')));
end
$f$;

revoke all on function wfo.fn_my_home_summary(), wfo.fn_team_home_summary(), wfo.fn_hr_home_summary(), wfo.fn_org_admin_home_summary() from public, anon;
grant execute on function wfo.fn_my_home_summary(), wfo.fn_team_home_summary(), wfo.fn_hr_home_summary(), wfo.fn_org_admin_home_summary() to authenticated, service_role;

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_my_home_summary()', 'execute') or has_function_privilege('anon', 'wfo.fn_team_home_summary()', 'execute')
     or has_function_privilege('anon', 'wfo.fn_hr_home_summary()', 'execute') or has_function_privilege('anon', 'wfo.fn_org_admin_home_summary()', 'execute')
     or not has_function_privilege('authenticated', 'wfo.fn_my_home_summary()', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_team_home_summary()', 'execute')
     or not has_function_privilege('authenticated', 'wfo.fn_hr_home_summary()', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_org_admin_home_summary()', 'execute') then
    raise exception 'HOME_POSTCHECK: the functions do not have the intended ACL. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261112282000', 'wfo_home_summaries');
commit;

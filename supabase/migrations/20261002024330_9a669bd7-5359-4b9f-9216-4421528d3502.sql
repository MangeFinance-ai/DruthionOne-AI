begin;

create or replace function wfo.fn_wfo_dashboard_summary()
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, wfo, admin
as $$
declare v_org bigint; v_result jsonb;
begin
  if admin.fn_session_must_change_password() then raise exception using errcode='42501', message='Password change required.'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org,array['WFO_DASHBOARD'],'READ') then raise exception using errcode='42501', message='Dashboard access denied.'; end if;
  select jsonb_build_object(
    'people', (select count(*) from wfo.wfo_employee where organization_id=v_org and employment_status='active'),
    'bench', (select count(*) from wfo.wfo_employee where organization_id=v_org and employment_status='active' and bench_status in ('available','partially_allocated')),
    'projects', (select count(*) from wfo.wfo_project where organization_id=v_org and status='active'),
    'pending_timesheets', (select count(*) from wfo.wfo_timesheet where organization_id=v_org and status='submitted'),
    'pending_leave', (select count(*) from wfo.wfo_leave_request where organization_id=v_org and status='pending'),
    'open_tasks', (select count(*) from wfo.wfo_task where organization_id=v_org and status in ('open','in_progress')),
    'leave_today', (select count(*) from wfo.wfo_leave_request where organization_id=v_org and status='approved' and current_date between start_date and end_date)
  ) into v_result;
  return v_result;
end;
$$;
revoke all on function wfo.fn_wfo_dashboard_summary() from public, anon;
grant execute on function wfo.fn_wfo_dashboard_summary() to authenticated, service_role;

create or replace function wfo.fn_wfo_org_chart()
returns table(employee_id uuid, employee_number text, first_name text, last_name text, preferred_name text, title text, department_id uuid, manager_employee_id uuid, work_location text, employment_status text)
language plpgsql
stable
security definer
set search_path = pg_catalog, wfo, admin
as $$
declare v_org bigint;
begin
  if admin.fn_session_must_change_password() then raise exception using errcode='42501', message='Password change required.'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org,array['WFO_HR_ORG_CHART'],'READ') then raise exception using errcode='42501', message='Organization chart access denied.'; end if;
  return query select e.employee_id,e.employee_number,e.first_name,e.last_name,e.preferred_name,e.title,e.department_id,e.manager_employee_id,e.work_location,e.employment_status from wfo.wfo_employee e where e.organization_id=v_org and e.employment_status in ('active','on_leave','on_notice') order by e.first_name,e.last_name;
end;
$$;
revoke all on function wfo.fn_wfo_org_chart() from public, anon;
grant execute on function wfo.fn_wfo_org_chart() to authenticated, service_role;

create or replace function wfo.fn_wfo_team_leave_calendar(p_start date, p_end date)
returns table(leave_request_id uuid, employee_id uuid, employee_name text, leave_type text, start_date date, end_date date, days numeric, status text)
language plpgsql
stable
security definer
set search_path = pg_catalog, wfo, admin
as $$
declare v_org bigint; v_manager uuid;
begin
  if admin.fn_session_must_change_password() then raise exception using errcode='42501', message='Password change required.'; end if;
  if p_start is null or p_end is null or p_end < p_start or p_end > p_start + 62 then raise exception using errcode='22023', message='Choose a valid calendar range of 63 days or fewer.'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null or not admin.fn_has_interface_privilege_in_org(v_org,array['WFO_TEAM_LEAVE'],'READ') then raise exception using errcode='42501', message='Team leave access denied.'; end if;
  select e.employee_id into v_manager from wfo.wfo_employee e where e.organization_id=v_org and e.auth_user_id=auth.uid() and e.employment_status in ('active','on_leave','on_notice') limit 1;
  if v_manager is null then return; end if;
  return query select l.leave_request_id,l.employee_id,concat_ws(' ',coalesce(nullif(e.preferred_name,''),e.first_name),e.last_name),l.leave_type,l.start_date,l.end_date,l.days,l.status from wfo.wfo_leave_request l join wfo.wfo_employee e on e.employee_id=l.employee_id and e.organization_id=l.organization_id where l.organization_id=v_org and e.manager_employee_id=v_manager and l.end_date>=p_start and l.start_date<=p_end and l.status in ('pending','approved') order by l.start_date,e.first_name,e.last_name;
end;
$$;
revoke all on function wfo.fn_wfo_team_leave_calendar(date,date) from public, anon;
grant execute on function wfo.fn_wfo_team_leave_calendar(date,date) to authenticated, service_role;

commit;
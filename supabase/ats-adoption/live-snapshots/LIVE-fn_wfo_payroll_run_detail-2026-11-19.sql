CREATE OR REPLACE FUNCTION wfo.fn_wfo_payroll_run_detail(p_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_runby uuid;
begin
  select organization_id, status, run_by_auth_user_id into v_org, v_status, v_runby from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Monthly Payroll.' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'run', (select jsonb_build_object(
        'run_id', r.run_id, 'organization_id', r.organization_id, 'payroll_month', r.payroll_month,
        'period_start', r.period_start, 'period_end', r.period_end, 'status', r.status, 'currency_code', r.currency_code,
        'total_gross', r.total_gross, 'total_deductions', r.total_deductions, 'total_net', r.total_net,
        'employee_count', r.employee_count, 'notes', r.notes, 'run_by_auth_user_id', r.run_by_auth_user_id,
        'approved_by_auth_user_id', r.approved_by_auth_user_id, 'approved_at', r.approved_at,
        'published_at', r.published_at, 'published_by_auth_user_id', r.published_by_auth_user_id)
      from wfo.wfo_payroll_run r where r.run_id = p_run_id),
    'payslips', coalesce((
      select jsonb_agg(jsonb_build_object(
        'payslip_id', p.payslip_id, 'employee_id', p.employee_id,
        'employee_name', trim(e.first_name || ' ' || e.last_name), 'employee_number', e.employee_number,
        'period_start', p.period_start, 'period_end', p.period_end, 'currency_code', p.currency_code,
        'gross_pay', p.gross_pay, 'total_deductions', p.total_deductions, 'net_pay', p.net_pay, 'status', p.status,
        'approved_at', p.approved_at, 'approved_by_auth_user_id', p.approved_by_auth_user_id,
        'published_at', p.published_at, 'published_by_auth_user_id', p.published_by_auth_user_id)
        order by e.employee_number)
      from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id
      where p.run_id = p_run_id), '[]'::jsonb));
end;
$function$

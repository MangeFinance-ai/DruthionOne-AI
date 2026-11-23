CREATE OR REPLACE FUNCTION wfo.fn_payroll_register(p_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select organization_id into v_org from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'EXPORT') then
    raise exception 'You do not have EXPORT permission on Monthly Payroll.' using errcode = '42501';
  end if;
  select jsonb_agg(jsonb_build_object(
      'employee_number', e.employee_number, 'employee_name', trim(e.first_name || ' ' || e.last_name),
      'period_start', p.period_start, 'period_end', p.period_end, 'currency', p.currency_code,
      'gross_pay', p.gross_pay,
      'tds', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.deduction_type = 'tds'), 0),
      'professional_tax', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.deduction_type = 'pt'), 0),
      'total_deductions', p.total_deductions, 'net_pay', p.net_pay, 'status', p.status) order by e.employee_number)
  into v_rows
  from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id where p.run_id = p_run_id;
  if v_rows is null then
    raise exception 'That run has no payslips to export.' using errcode = '23514';
  end if;
  insert into wfo.wfo_payroll_download_log (organization_id, kind, run_id, actor_auth_user_id)
  values (v_org, 'register_csv', p_run_id, auth.uid());
  return v_rows;
end;
$function$

CREATE OR REPLACE FUNCTION wfo.fn_wfo_payroll_runs(p_organization_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Monthly Payroll.' using errcode = '42501';
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'run_id', r.run_id, 'organization_id', r.organization_id, 'payroll_month', r.payroll_month,
      'period_start', r.period_start, 'period_end', r.period_end, 'status', r.status, 'currency_code', r.currency_code,
      'total_gross', r.total_gross, 'total_deductions', r.total_deductions, 'total_net', r.total_net,
      'employee_count', r.employee_count, 'notes', r.notes, 'run_by_auth_user_id', r.run_by_auth_user_id,
      'approved_by_auth_user_id', r.approved_by_auth_user_id, 'approved_at', r.approved_at,
      'published_at', r.published_at, 'published_by_auth_user_id', r.published_by_auth_user_id,
      'payslips_draft', (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'draft'),
      'payslips_approved', (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'approved'),
      'payslips_published', (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'published'))
      order by r.payroll_month desc, r.created_at desc)
    from wfo.wfo_payroll_run r where r.organization_id = p_organization_id), '[]'::jsonb);
end;
$function$

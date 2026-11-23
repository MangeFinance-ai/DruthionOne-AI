CREATE OR REPLACE FUNCTION wfo.fn_payroll_report_department_cost(p_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_depts jsonb;
  v_people jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  with s as (
    select e.employee_number, coalesce(dep.department_name, 'No department') as department_name, dep.department_id, p.gross_pay, p.total_deductions, p.net_pay,
           coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employer'), 0) as employer_cost
    from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id
    left join wfo.wfo_department dep on dep.department_id = e.department_id and dep.organization_id = v_org
    where p.run_id = p_run_id and p.organization_id = v_org
  )
  select
    (select coalesce(jsonb_agg(jsonb_build_object('department_id', x.department_id, 'department_name', x.department_name, 'employees', x.n, 'gross', x.gross, 'deductions', x.ded, 'net', x.net,
              'employer_cost', x.employer, 'percent_of_gross', case when x.total_gross = 0 then 0 else round(x.gross / x.total_gross * 100, 1) end) order by x.gross desc, x.department_name), '[]'::jsonb)
     from (select t.department_id, t.department_name, count(*) as n, coalesce(sum(t.gross_pay), 0) as gross, coalesce(sum(t.total_deductions), 0) as ded, coalesce(sum(t.net_pay), 0) as net,
                  sum(t.employer_cost) as employer, sum(coalesce(sum(t.gross_pay), 0)) over () as total_gross
           from s t group by t.department_id, t.department_name) x),
    (select coalesce(jsonb_agg(jsonb_build_object('employee_number', t.employee_number, 'department_name', t.department_name) order by t.employee_number), '[]'::jsonb) from s t)
  into v_depts, v_people;
  return jsonb_build_object('run_id', p_run_id, 'currency_code', v_currency, 'departments', v_depts, 'people', v_people);
end
$function$

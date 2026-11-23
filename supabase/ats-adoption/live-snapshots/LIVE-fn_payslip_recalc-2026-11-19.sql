CREATE OR REPLACE FUNCTION wfo.fn_payslip_recalc(p_payslip_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_run_id uuid;
  v_gross  numeric;
  v_basic  numeric;
  v_ded    numeric;
begin
  select run_id into v_run_id from wfo.wfo_payslip where payslip_id = p_payslip_id;

  select coalesce(sum(amount), 0), coalesce(sum(amount) filter (where earning_type = 'basic'), 0)
    into v_gross, v_basic
  from wfo.wfo_payslip_earning where payslip_id = p_payslip_id;

  -- Lines whose source is 'manual' stay exactly as the user set them.
  update wfo.wfo_payslip_deduction d
  set base_amount = case d.calculation_method when 'percentage_of_gross' then v_gross else v_basic end,
      amount = round(case d.calculation_method when 'percentage_of_gross' then v_gross else v_basic end * d.percentage / 100, 2),
      updated_at = now()
  where d.payslip_id = p_payslip_id
    and d.source = 'auto'
    and d.calculation_method in ('percentage_of_gross', 'percentage_of_basic')
    and d.percentage is not null;

  select coalesce(sum(amount), 0) into v_ded
  from wfo.wfo_payslip_deduction where payslip_id = p_payslip_id and borne_by = 'employee';

  update wfo.wfo_payslip
  set gross_pay = v_gross, total_deductions = v_ded, net_pay = v_gross - v_ded
  where payslip_id = p_payslip_id;

  if v_run_id is not null then
    update wfo.wfo_payroll_run r
    set total_gross = s.g, total_deductions = s.d, total_net = s.n, employee_count = s.c, updated_at = now()
    from (select coalesce(sum(gross_pay), 0) g, coalesce(sum(total_deductions), 0) d,
                 coalesce(sum(net_pay), 0) n, count(*)::integer c
          from wfo.wfo_payslip where run_id = v_run_id) s
    where r.run_id = v_run_id;
  end if;
end;
$function$

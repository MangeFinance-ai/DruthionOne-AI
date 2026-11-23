CREATE OR REPLACE FUNCTION wfo.fn_payroll_readiness(p_organization_id bigint, p_payroll_month date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_currency text;
  v_start    date;
  v_end      date;
  v_run      jsonb;
  v_people   jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is null or p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_HOME', 'MFIN_PAYROLL_RUN', 'MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Payroll.' using errcode = '42501';
  end if;
  if p_payroll_month is null or date_trunc('month', p_payroll_month)::date <> p_payroll_month then
    raise exception 'The payroll month must be the first day of a calendar month.' using errcode = '23514';
  end if;
  v_start := p_payroll_month;
  v_end   := (p_payroll_month + interval '1 month - 1 day')::date;

  select coalesce(nullif(btrim(o.currency_code), ''), 'USD') into v_currency from admin.organization o where o.organization_id = p_organization_id;
  v_currency := coalesce(v_currency, 'USD');

  select jsonb_build_object('run_id', r.run_id, 'status', r.status) into v_run
  from wfo.wfo_payroll_run r where r.organization_id = p_organization_id and r.payroll_month = p_payroll_month and r.status <> 'cancelled'
  order by r.created_at desc limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
           'employee_id', x.employee_id, 'employee_number', x.employee_number, 'display_name', x.display_name,
           'has_pay', x.has_pay, 'gross_monthly', x.gross, 'has_bank', x.has_bank, 'has_tax', x.has_tax,
           'ready', (x.has_pay and x.has_bank and x.has_tax), 'will_be_in_run', x.has_pay,
           'issues', to_jsonb(array_remove(array[case when not x.has_pay then 'No pay set' end, case when not x.has_bank then 'No bank account' end, case when not x.has_tax then 'No tax profile' end], null))
         ) order by x.employee_number), '[]'::jsonb) into v_people
  from (
    select e.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name) as display_name,
           coalesce(pay.has_pay, false) as has_pay, coalesce(pay.gross, 0) as gross,
           exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = e.employee_id and b.status) as has_bank,
           exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = e.employee_id and t.status) as has_tax
    from wfo.wfo_employee e
    left join lateral (
      select bool_or(l.amount > 0) as has_pay, sum(l.amount) as gross
      from (select distinct on (c.compensation_type) c.amount
            from wfo.wfo_employee_compensation c
            where c.employee_id = e.employee_id and c.organization_id = p_organization_id and c.status = true
              and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
            order by c.compensation_type, c.effective_from desc) l
    ) pay on true
    where e.organization_id = p_organization_id and e.employment_status = 'active'
  ) x;

  return jsonb_build_object('organization_id', p_organization_id, 'payroll_month', p_payroll_month, 'currency_code', v_currency, 'existing_run', v_run, 'people', v_people);
end
$function$

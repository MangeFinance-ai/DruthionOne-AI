-- ROLLBACK for file 41a (generator_entity_scoped_components, ledger 20261112105000). PROPOSED, NOT APPLIED.
-- Restores wfo.fn_wfo_generate_payroll_run(bigint, date) to the live text it replaced (md5 2a3de28fc966aeb49e4d9b2805532451).
-- Refuses to run if the function is no longer the 41a body (md5 0315411abd02dfd7e72fd73f0a7d70e5): something replaced it since, and this rollback would silently undo that.
-- Grants are untouched. Run it BEFORE rolling back file 41: while 41a is in place the generator reads legal_entity_uuid, so a generate after 41 is rolled back would fail.

begin;

do $preflight$
declare v_md5 text;
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112105000') then
    raise exception 'C4A_ROLLBACK_DRIFT: ledger row 20261112105000 is not there; file 41a is not applied. Nothing was changed.';
  end if;
  select md5(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure)) into v_md5;
  if v_md5 <> '0315411abd02dfd7e72fd73f0a7d70e5' then
    raise exception 'C4A_ROLLBACK_DRIFT: the live function is not the 41a body (md5 %). Nothing was changed.', v_md5;
  end if;
end $preflight$;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_generate_payroll_run(p_organization_id bigint, p_payroll_month date)
 RETURNS wfo.wfo_payroll_run
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare

  v_run         wfo.wfo_payroll_run;
  v_currency    text;
  v_emp         record;
  v_comp        record;
  v_cfg         record;
  v_slip        uuid;
  v_order       integer;
  v_amount      numeric;
  v_basic       numeric;
  v_gross       numeric;
  v_type        text;
  v_label       text;
  v_dtype       text;
  v_made        integer := 0;
  v_skipped     integer := 0;
  v_start       date;
  v_end         date;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_MONTHLY_PAYROLL'], 'CREATE') then
    raise exception 'You do not have CREATE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if p_payroll_month is null or date_trunc('month', p_payroll_month)::date <> p_payroll_month then
    raise exception 'p_payroll_month must be the first day of a calendar month.' using errcode = '23514';
  end if;
  v_start := p_payroll_month;
  v_end   := (p_payroll_month + interval '1 month - 1 day')::date;

  perform pg_advisory_xact_lock(hashtextextended('payroll_run:' || p_organization_id::text || ':' || p_payroll_month::text, 0));
  if exists (select 1 from wfo.wfo_payroll_run
             where organization_id = p_organization_id and payroll_month = p_payroll_month and status <> 'cancelled') then
    raise exception 'A payroll run already exists for this organization and month.' using errcode = '23505';
  end if;

  select coalesce(nullif(trim(currency_code), ''), 'USD') into v_currency
  from admin.organization where organization_id = p_organization_id;
  v_currency := coalesce(v_currency, 'USD');

  insert into wfo.wfo_payroll_run (organization_id, payroll_month, period_start, period_end, status, currency_code,
                                   run_by_auth_user_id, employee_count)
  values (p_organization_id, p_payroll_month, v_start, v_end, 'draft', v_currency, auth.uid(), 0)
  returning * into v_run;

  for v_emp in
    select e.employee_id from wfo.wfo_employee e
    where e.organization_id = p_organization_id and e.employment_status = 'active'
    order by e.employee_number
  loop
    -- Latest-starting active compensation row per type that overlaps the pay period.
    if not exists (select 1 from wfo.wfo_employee_compensation c
                   where c.employee_id = v_emp.employee_id and c.organization_id = p_organization_id and c.status = true
                     and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)) then
      v_skipped := v_skipped + 1;
      continue;
    end if;

    insert into wfo.wfo_payslip (organization_id, employee_id, run_id, period_start, period_end, currency_code,
                                 status, gross_pay, total_deductions, net_pay, generated_at)
    values (p_organization_id, v_emp.employee_id, v_run.run_id, v_start, v_end, v_currency, 'draft', 0, 0, 0, now())
    returning payslip_id into v_slip;

    -- Earnings from compensation rows. Display order: Basic, HRA, Transport, Other, Wellbeing, Bonus, rest.
    for v_comp in
      select distinct on (c.compensation_type) c.compensation_type, c.amount
      from wfo.wfo_employee_compensation c
      where c.employee_id = v_emp.employee_id and c.organization_id = p_organization_id and c.status = true
        and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
      order by c.compensation_type, c.effective_from desc
    loop
      -- A compensation row of 0 means "no such pay": no line, so nothing prints as a 0.00 earning row. Lines the user adds by
      -- hand (source 'manual') are kept at any amount.
      if v_comp.amount = 0 then continue; end if;
      v_type := lower(v_comp.compensation_type);
      case
        when v_type in ('basic', 'basic_salary') then v_order := 1; v_dtype := 'basic'; v_label := 'Basic Salary';
        when v_type = 'hra' then v_order := 2; v_dtype := 'hra'; v_label := 'House Rent Allowances';
        when v_type = 'transport_allowance' then v_order := 3; v_dtype := 'allowance'; v_label := 'Transport Allowance';
        when v_type = 'other_allowance' then v_order := 4; v_dtype := 'other'; v_label := 'Other Allowances';
        when v_type = 'wellbeing_subsidy' then v_order := 5; v_dtype := 'allowance'; v_label := 'Wellbeing Subsidy';
        when v_type = 'bonus' then v_order := 6; v_dtype := 'bonus'; v_label := 'Bonus';
        else v_order := 7; v_dtype := 'other'; v_label := initcap(replace(v_type, '_', ' '));
      end case;
      insert into wfo.wfo_payslip_earning (payslip_id, organization_id, earning_type, component_label, calculation_method,
                                           amount, currency_code, source, display_order, is_locked)
      values (v_slip, p_organization_id, v_dtype, v_label, 'manual', v_comp.amount, v_currency, 'auto', v_order, false);
    end loop;

    select coalesce(sum(amount) filter (where earning_type = 'basic'), 0) into v_basic
    from wfo.wfo_payslip_earning where payslip_id = v_slip;

    -- Earning config rows that compute an amount (manual config rows are ignored: the compensation rows own them).
    v_order := 100;
    for v_cfg in
      select * from wfo.wfo_payroll_component_config cc
      where cc.organization_id = p_organization_id and cc.legal_entity_id is null and cc.is_active = true
        and cc.component_category = 'earning'
        and cc.calculation_method in ('fixed', 'percentage_of_basic', 'percentage_of_gross')
        and cc.effective_from <= v_end and (cc.effective_to is null or cc.effective_to >= v_start)
      order by (cc.calculation_method = 'percentage_of_gross'), cc.display_order nulls last, cc.component_label
    loop
      v_order := v_order + 1;
      select coalesce(sum(amount), 0) into v_gross from wfo.wfo_payslip_earning where payslip_id = v_slip;
      v_amount := case v_cfg.calculation_method
        when 'fixed' then coalesce(v_cfg.fixed_amount, 0)
        when 'percentage_of_basic' then round(v_basic * coalesce(v_cfg.percentage, 0) / 100, 2)
        else round(v_gross * coalesce(v_cfg.percentage, 0) / 100, 2) end;
      v_dtype := case when v_cfg.component_type in ('basic', 'hra', 'allowance', 'bonus', 'other') then v_cfg.component_type else 'other' end;
      insert into wfo.wfo_payslip_earning (payslip_id, organization_id, config_id, earning_type, component_label, description,
                                           calculation_method, base_amount, percentage, amount, currency_code, source, display_order, is_locked)
      values (v_slip, p_organization_id, v_cfg.config_id, v_dtype, v_cfg.component_label, v_cfg.description,
              v_cfg.calculation_method,
              case v_cfg.calculation_method when 'percentage_of_basic' then v_basic when 'percentage_of_gross' then v_gross end,
              v_cfg.percentage, v_amount, v_currency, 'auto', v_order, false);
    end loop;

    select coalesce(sum(amount), 0) into v_gross from wfo.wfo_payslip_earning where payslip_id = v_slip;

    -- Deductions from config. slab and manual rows are written at 0 (Professional Tax prints 0.00).
    v_order := 0;
    for v_cfg in
      select * from wfo.wfo_payroll_component_config cc
      where cc.organization_id = p_organization_id and cc.legal_entity_id is null and cc.is_active = true
        and cc.component_category = 'deduction'
        and cc.effective_from <= v_end and (cc.effective_to is null or cc.effective_to >= v_start)
      order by cc.display_order nulls last, cc.component_label
    loop
      v_order := v_order + 1;
      v_amount := case v_cfg.calculation_method
        when 'fixed' then coalesce(v_cfg.fixed_amount, 0)
        when 'percentage_of_basic' then round(v_basic * coalesce(v_cfg.percentage, 0) / 100, 2)
        when 'percentage_of_gross' then round(v_gross * coalesce(v_cfg.percentage, 0) / 100, 2)
        else 0 end;
      v_dtype := case when v_cfg.component_type in ('pf_employee', 'pf_employer', 'pt', 'tds', 'advance', 'loan', 'other')
                      then v_cfg.component_type else 'other' end;
      insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, config_id, deduction_type, component_label, description,
                                             calculation_method, base_amount, percentage, amount, currency_code, borne_by,
                                             show_on_payslip, is_statutory, statutory_code, source, display_order, is_locked)
      values (v_slip, p_organization_id, v_cfg.config_id, v_dtype, v_cfg.component_label, v_cfg.description,
              v_cfg.calculation_method,
              case v_cfg.calculation_method when 'percentage_of_basic' then v_basic when 'percentage_of_gross' then v_gross end,
              v_cfg.percentage, v_amount, v_currency,
              case when v_cfg.borne_by = 'employer' then 'employer' else 'employee' end,
              true, v_cfg.is_statutory, v_cfg.statutory_code, 'auto', v_order, false);
    end loop;

    perform wfo.fn_payslip_recalc(v_slip);
    v_made := v_made + 1;
  end loop;

  if v_made = 0 then
    raise exception 'No active employee has compensation effective in that month, so there is nothing to generate.' using errcode = '23514';
  end if;

  update wfo.wfo_payroll_run
  set notes = v_made || case when v_made = 1 then ' payslip generated, ' else ' payslips generated, ' end
              || v_skipped || case when v_skipped = 1 then ' employee skipped' else ' employees skipped' end || ' (no compensation)',
      updated_at = now()
  where run_id = v_run.run_id
  returning * into v_run;

  return v_run;
end;
$function$;

do $postcheck$
begin
  if md5(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure)) <> '2a3de28fc966aeb49e4d9b2805532451' then
    raise exception 'C4A_ROLLBACK_POSTCHECK: the restored function is not the original. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112105000';

commit;

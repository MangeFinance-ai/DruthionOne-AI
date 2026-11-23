-- ROLLBACK for file 74 (ledger 20261119074000). PROPOSED, NOT APPLIED.
-- Restores the three replaced functions BYTE FOR BYTE from the live definitions of 19 Nov 2026 (live-snapshots/LIVE-*-2026-11-19.sql), asserts each restored md5 equals the baseline,
-- then drops the objects this file created, in reverse order. It touches no data: runs already generated for an entity keep their entity (that column is file 41's) and stay valid.
-- Refuses if file 75 or a later payroll file is applied (those files replace some of these functions again): roll those back first.
begin;
do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119074000') then
    raise exception 'PAY74_ROLLBACK_DRIFT: ledger row 20261119074000 is not there; file 74 is not applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119074000' and name in ('payroll_employer_cost', 'payroll_ledger_posting', 'payroll_salary_payments', 'payroll_statutory_ledger', 'payroll_tax_engine_a')) then
    raise exception 'PAY74_ROLLBACK_REFUSED: a later payroll file is applied and replaces these functions again. Roll that back first. Nothing was changed.';
  end if;
end $preflight$;

drop trigger trg_wfo_20_run_entity_required on wfo.wfo_payroll_run;
drop function wfo.fn_wfo_require_run_entity();
drop index wfo.wfo_payroll_run_entity_month_uq;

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
    select e.employee_id, e.legal_entity_uuid from wfo.wfo_employee e
    where e.organization_id = p_organization_id and e.employment_status = 'active'
    order by e.employee_number
  loop
    -- C4 / item 4: a component config row applies to this employee when it names no legal entity (every entity) or names the employee's own (wfo_employee.legal_entity_uuid).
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
      where cc.organization_id = p_organization_id and cc.legal_entity_id is null and (cc.legal_entity_uuid is null or cc.legal_entity_uuid = v_emp.legal_entity_uuid) and cc.is_active = true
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
      where cc.organization_id = p_organization_id and cc.legal_entity_id is null and (cc.legal_entity_uuid is null or cc.legal_entity_uuid = v_emp.legal_entity_uuid) and cc.is_active = true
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

CREATE OR REPLACE FUNCTION wfo.fn_wfo_approve_payroll_run(p_run_id uuid)
 RETURNS wfo.wfo_payroll_run
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_runby uuid;
  v_n integer;
  v_run wfo.wfo_payroll_run;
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
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'APPROVE') then
    raise exception 'You do not have APPROVE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'draft' then
    raise exception 'Run is % and cannot be approved; only a draft run can be.', v_status using errcode = '23514';
  end if;
  -- Owner's decision of 2 Nov 2026 (one person, one account): the maker-checker refusal is skipped for an organization admin of this run's organization.
  -- The check is modelled on mfin.fn_mfin_can_reveal_bank: an active user_role holding an active ORG_ADMIN role in that organization, and a usable session account.
  if v_runby is not null and v_runby = auth.uid()
     and not (admin.fn_session_account_usable()
              and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                          where ur.auth_user_id = auth.uid() and ur.organization_id = v_org and ur.status and r.role_code = 'ORG_ADMIN' and r.status)) then
    raise exception 'You generated this run, so someone else must approve it.' using errcode = '42501';
  end if;
  update wfo.wfo_payslip set status = 'approved', approved_by_auth_user_id = auth.uid(), approved_at = now()
  where run_id = p_run_id and status = 'draft';
  get diagnostics v_n = row_count;
  if v_n = 0 then
    raise exception 'There is no draft payslip to approve.' using errcode = '23514';
  end if;
  update wfo.wfo_payroll_run
  set status = 'processing', approved_at = now(), approved_by_auth_user_id = auth.uid(), updated_at = now()
  where run_id = p_run_id returning * into v_run;
  return v_run;
end;
$function$;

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
$function$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_wfo_generate_payroll_run') is distinct from '779982c5e2744b08234e565dd194149d'
     or (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_wfo_approve_payroll_run') is distinct from '43c8328f46fee0beabf3411141fad098'
     or (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_payroll_readiness') is distinct from '82e918054b7adfcacf31458b40485a6b' then
    raise exception 'PAY74_ROLLBACK_POSTCHECK: a restored function does not have its baseline md5. Rolling back this rollback.';
  end if;
end $postcheck$;

drop function wfo.fn_wfo_generate_payroll_run_for_entity(bigint, date, uuid);
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261119074000';
commit;

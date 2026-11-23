-- PROPOSED -- NOT APPLIED. Legal entity on every payroll run; the run's currency comes from the entity (file 74 of the payroll-to-ledger fix; spec section 8.2).
-- Records itself in supabase_migrations.schema_migrations as 20261119074000 (name payroll_run_legal_entity). Apply AFTER file 73 (ledger 20261119073000).
-- The live ledger latest was 20261118022744 on 18 Nov 2026; the version must stay GREATER than any live row (the preflight checks).
-- Replaces (byte-exact live copies are in live-snapshots/LIVE-*-2026-11-19.sql; md5 of pg_proc.prosrc read live on 19 Nov 2026; all three matched the spec baseline):
--   wfo.fn_wfo_generate_payroll_run(bigint,date)  md5 779982c5e2744b08234e565dd194149d  becomes a thin wrapper (same signature, so no second overload)
--   wfo.fn_wfo_approve_payroll_run(uuid)          md5 43c8328f46fee0beabf3411141fad098  adds ONE guard: a run with no legal entity cannot be approved
--   wfo.fn_payroll_readiness(bigint,date)         md5 82e918054b7adfcacf31458b40485a6b  adds keys only (employees_without_entity, entities, compensation_currency_mismatch, config_rows_not_generated, and has_entity on each person)
--   Each is restated SECURITY DEFINER with search_path = wfo, pg_temp (the live settings).
-- Creates: wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)  (the live generator body with ONLY the entity and currency changes listed below);
--          wfo.fn_wfo_require_run_entity() + trigger trg_wfo_20_run_entity_required (BEFORE INSERT on wfo.wfo_payroll_run; sorts after the live trg_wfo_00_entity_in_org and trg_wfo_10_entity_currency);
--          unique index wfo_payroll_run_entity_month_uq (organization, entity, month) where not cancelled and entity not null.
-- Drops: none. No row is updated, deleted or inserted by this file. The nine legacy runs keep legal_entity_uuid NULL: they are test data and are never tagged (spec 8.2; excluded from the ledger by file 76 after the owner's yes, Q20).
-- What the new generator changes from the live one, and nothing else:
--   * takes p_legal_entity_id; it must be an ACTIVE entity of the organization with a functional currency (23514 otherwise);
--   * run and payslip currency = the entity's functional currency (no organization currency, no 'USD' fallback);
--   * writes legal_entity_uuid on the run, every payslip, earning line and deduction line;
--   * one run per organization, ENTITY and month (advisory lock key includes the entity); a legacy run with no entity still blocks the month with a clear message;
--   * only employees assigned to that entity are included; employees with no entity are counted in the run notes and left out;
--   * compensation counts only in the entity's currency (a blank currency reads as the entity's, as file 63 does); a person paid only in another currency is skipped and counted;
--   * component config rows apply only when their currency is blank or the entity's (the live entity-scope condition is unchanged).
-- Behaviour change on the live screen: the old generate call now works only for an organization with exactly ONE active legal entity; otherwise it raises "Choose a legal entity for this run." Deploy the front end that picks an entity in the same window (spec section 13).
-- Errors used: 28000, 42501, 23514, 23505, P0002.
-- APPROVAL REQUIRED: the owner applies this file after a yes to this file. Claude Code never applies it. Run 74_payroll_run_legal_entity_SNAPSHOT.sql first.

begin;

do $preflight$
declare v_missing text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119074000') then
    raise exception 'PAY74_DRIFT: ledger row 20261119074000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119074000') then
    raise exception 'PAY74_DRIFT: a ledger row newer than 20261119074000 exists. Change this file''s version to be greater than the live latest. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119073000') then
    raise exception 'PAY74_DRIFT: file 73 (ledger 20261119073000) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version in ('20261112100000')) then
    raise exception 'PAY74_DRIFT: file 41 (ledger 20261112100000, the entity columns and triggers) is not applied. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)') is not null or to_regprocedure('wfo.fn_wfo_require_run_entity()') is not null
     or to_regclass('wfo.wfo_payroll_run_entity_month_uq') is not null then
    raise exception 'PAY74_DRIFT: one of the objects this file creates already exists. Nothing was changed.';
  end if;
  -- The three functions to be replaced must still be the live definitions this file was written from, and be single (no overload).
  if (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_wfo_generate_payroll_run','fn_wfo_approve_payroll_run','fn_payroll_readiness')) <> 3
     or (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_wfo_generate_payroll_run') is distinct from '779982c5e2744b08234e565dd194149d' then
    raise exception 'PAY74_DRIFT: wfo.fn_wfo_generate_payroll_run has changed (or has an overload) since the baseline 779982c5e2744b08234e565dd194149d. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_wfo_approve_payroll_run') is distinct from '43c8328f46fee0beabf3411141fad098' then
    raise exception 'PAY74_DRIFT: wfo.fn_wfo_approve_payroll_run has changed since the baseline 43c8328f46fee0beabf3411141fad098. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_payroll_readiness') is distinct from '82e918054b7adfcacf31458b40485a6b' then
    raise exception 'PAY74_DRIFT: wfo.fn_payroll_readiness has changed since the baseline 82e918054b7adfcacf31458b40485a6b. Nothing was changed.';
  end if;
  -- The two live entity triggers (file 41) must be there: this file's trigger is named to fire after them.
  if (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and not tgisinternal and tgname in ('trg_wfo_00_entity_in_org','trg_wfo_10_entity_currency')) <> 2 then
    raise exception 'PAY74_DRIFT: the file 41 triggers trg_wfo_00_entity_in_org and trg_wfo_10_entity_currency are not both on wfo.wfo_payroll_run. Nothing was changed.';
  end if;
  select string_agg(x.t || '.' || x.c, ', ') into v_missing
    from (values
      ('wfo.wfo_payroll_run','legal_entity_uuid'), ('wfo.wfo_payslip','legal_entity_uuid'), ('wfo.wfo_payslip_earning','legal_entity_uuid'), ('wfo.wfo_payslip_deduction','legal_entity_uuid'),
      ('wfo.wfo_employee','legal_entity_uuid'), ('wfo.wfo_employee_compensation','currency_code'), ('wfo.wfo_payroll_component_config','currency_code'),
      ('wfo.wfo_payroll_component_config','component_category'), ('wfo.wfo_payroll_component_config','legal_entity_uuid'),
      ('mfin.legal_entity','functional_currency_code'), ('mfin.accounting_book','book_type'), ('mfin.bank_account','gl_account_id'),
      ('mfin.payroll_account_role','is_required'), ('mfin.payroll_account_map','role_code')
    ) as x(t, c)
   where not exists (select 1 from information_schema.columns k where k.table_schema = split_part(x.t, '.', 1) and k.table_name = split_part(x.t, '.', 2) and k.column_name = x.c);
  if v_missing is not null then
    raise exception 'PAY74_DRIFT: expected column(s) not found: %. Nothing was changed.', v_missing;
  end if;
  -- The unique index below must be creatable.
  if exists (select 1 from wfo.wfo_payroll_run where status <> 'cancelled' and legal_entity_uuid is not null group by organization_id, legal_entity_uuid, payroll_month having count(*) > 1) then
    raise exception 'PAY74_DRIFT: two non-cancelled runs already share an organization, entity and month. Nothing was changed.';
  end if;
end $preflight$;

-- ───────────── 1. the generator for an entity (the live body, edited only as listed in the header) ─────────────
CREATE FUNCTION wfo.fn_wfo_generate_payroll_run_for_entity(p_organization_id bigint, p_payroll_month date, p_legal_entity_id uuid)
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
  v_le          mfin.legal_entity;
  v_no_ccy      integer := 0;
  v_unassigned  integer := 0;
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

  -- File 74: the run belongs to ONE legal entity of this organization, and its currency IS that entity's functional currency (no organization currency, no 'USD' fallback).
  select * into v_le from mfin.legal_entity le where le.id = p_legal_entity_id and le.organization_id = p_organization_id;
  if not found or upper(v_le.status) <> 'ACTIVE' then
    raise exception 'That legal entity belongs to another organization or is not active.' using errcode = '23514';
  end if;
  if nullif(btrim(v_le.functional_currency_code), '') is null then
    raise exception 'This legal entity has no functional currency. Set one before running payroll.' using errcode = '23514';
  end if;
  v_currency := btrim(v_le.functional_currency_code);

  perform pg_advisory_xact_lock(hashtextextended('payroll_run:' || p_organization_id::text || ':' || p_legal_entity_id::text || ':' || p_payroll_month::text, 0));
  if exists (select 1 from wfo.wfo_payroll_run
             where organization_id = p_organization_id and legal_entity_uuid = p_legal_entity_id and payroll_month = p_payroll_month and status <> 'cancelled') then
    raise exception 'A payroll run already exists for this legal entity and month.' using errcode = '23505';
  end if;
  -- A legacy run with no legal entity still blocks the month (it cannot be tagged afterwards): cancel it and generate again for the entity.
  if exists (select 1 from wfo.wfo_payroll_run
             where organization_id = p_organization_id and legal_entity_uuid is null and payroll_month = p_payroll_month and status <> 'cancelled') then
    raise exception 'A payroll run with no legal entity already exists for this month. Cancel it, then generate the run for a legal entity.' using errcode = '23505';
  end if;
  select count(*) into v_unassigned from wfo.wfo_employee e
   where e.organization_id = p_organization_id and e.employment_status = 'active' and e.legal_entity_uuid is null;

  insert into wfo.wfo_payroll_run (organization_id, payroll_month, period_start, period_end, status, currency_code,
                                   run_by_auth_user_id, employee_count, legal_entity_uuid)
  values (p_organization_id, p_payroll_month, v_start, v_end, 'draft', v_currency, auth.uid(), 0, p_legal_entity_id)
  returning * into v_run;

  for v_emp in
    select e.employee_id, e.legal_entity_uuid from wfo.wfo_employee e
    where e.organization_id = p_organization_id and e.employment_status = 'active' and e.legal_entity_uuid = p_legal_entity_id
    order by e.employee_number
  loop
    -- C4 / item 4: a component config row applies to this employee when it names no legal entity (every entity) or names the employee's own (wfo_employee.legal_entity_uuid).
    -- Latest-starting active compensation row per type that overlaps the pay period.
    -- File 74: only compensation in the entity's currency counts (a blank currency is read as the entity's, as file 63 does). A person whose ONLY pay is in another currency is skipped and counted.
    if not exists (select 1 from wfo.wfo_employee_compensation c
                   where c.employee_id = v_emp.employee_id and c.organization_id = p_organization_id and c.status = true
                     and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
                     and (nullif(btrim(c.currency_code), '') is null or btrim(c.currency_code) = v_currency)) then
      if exists (select 1 from wfo.wfo_employee_compensation c
                 where c.employee_id = v_emp.employee_id and c.organization_id = p_organization_id and c.status = true
                   and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)) then
        v_no_ccy := v_no_ccy + 1;
      else
        v_skipped := v_skipped + 1;
      end if;
      continue;
    end if;

    insert into wfo.wfo_payslip (organization_id, employee_id, run_id, period_start, period_end, currency_code,
                                 status, gross_pay, total_deductions, net_pay, generated_at, legal_entity_uuid)
    values (p_organization_id, v_emp.employee_id, v_run.run_id, v_start, v_end, v_currency, 'draft', 0, 0, 0, now(), p_legal_entity_id)
    returning payslip_id into v_slip;

    -- Earnings from compensation rows. Display order: Basic, HRA, Transport, Other, Wellbeing, Bonus, rest.
    for v_comp in
      select distinct on (c.compensation_type) c.compensation_type, c.amount
      from wfo.wfo_employee_compensation c
      where c.employee_id = v_emp.employee_id and c.organization_id = p_organization_id and c.status = true
        and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
        and (nullif(btrim(c.currency_code), '') is null or btrim(c.currency_code) = v_currency)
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
                                           amount, currency_code, source, display_order, is_locked, legal_entity_uuid)
      values (v_slip, p_organization_id, v_dtype, v_label, 'manual', v_comp.amount, v_currency, 'auto', v_order, false, p_legal_entity_id);
    end loop;

    select coalesce(sum(amount) filter (where earning_type = 'basic'), 0) into v_basic
    from wfo.wfo_payslip_earning where payslip_id = v_slip;

    -- Earning config rows that compute an amount (manual config rows are ignored: the compensation rows own them).
    v_order := 100;
    for v_cfg in
      select * from wfo.wfo_payroll_component_config cc
      where cc.organization_id = p_organization_id and cc.legal_entity_id is null and (cc.legal_entity_uuid is null or cc.legal_entity_uuid = v_emp.legal_entity_uuid) and cc.is_active = true
        and cc.component_category = 'earning'
        and (cc.currency_code is null or btrim(cc.currency_code) = v_currency)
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
                                           calculation_method, base_amount, percentage, amount, currency_code, source, display_order, is_locked, legal_entity_uuid)
      values (v_slip, p_organization_id, v_cfg.config_id, v_dtype, v_cfg.component_label, v_cfg.description,
              v_cfg.calculation_method,
              case v_cfg.calculation_method when 'percentage_of_basic' then v_basic when 'percentage_of_gross' then v_gross end,
              v_cfg.percentage, v_amount, v_currency, 'auto', v_order, false, p_legal_entity_id);
    end loop;

    select coalesce(sum(amount), 0) into v_gross from wfo.wfo_payslip_earning where payslip_id = v_slip;

    -- Deductions from config. slab and manual rows are written at 0 (Professional Tax prints 0.00).
    v_order := 0;
    for v_cfg in
      select * from wfo.wfo_payroll_component_config cc
      where cc.organization_id = p_organization_id and cc.legal_entity_id is null and (cc.legal_entity_uuid is null or cc.legal_entity_uuid = v_emp.legal_entity_uuid) and cc.is_active = true
        and cc.component_category = 'deduction'
        and (cc.currency_code is null or btrim(cc.currency_code) = v_currency)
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
                                             show_on_payslip, is_statutory, statutory_code, source, display_order, is_locked, legal_entity_uuid)
      values (v_slip, p_organization_id, v_cfg.config_id, v_dtype, v_cfg.component_label, v_cfg.description,
              v_cfg.calculation_method,
              case v_cfg.calculation_method when 'percentage_of_basic' then v_basic when 'percentage_of_gross' then v_gross end,
              v_cfg.percentage, v_amount, v_currency,
              case when v_cfg.borne_by = 'employer' then 'employer' else 'employee' end,
              true, v_cfg.is_statutory, v_cfg.statutory_code, 'auto', v_order, false, p_legal_entity_id);
    end loop;

    perform wfo.fn_payslip_recalc(v_slip);
    v_made := v_made + 1;
  end loop;

  if v_made = 0 then
    raise exception 'No active employee has compensation effective in that month, so there is nothing to generate.' using errcode = '23514';
  end if;

  update wfo.wfo_payroll_run
  set notes = v_made || case when v_made = 1 then ' payslip generated, ' else ' payslips generated, ' end
              || v_skipped || case when v_skipped = 1 then ' employee skipped' else ' employees skipped' end || ' (no compensation)'
              || case when v_no_ccy > 0 then '; ' || v_no_ccy || case when v_no_ccy = 1 then ' employee skipped' else ' employees skipped' end || ' (compensation currency differs from the entity currency ' || v_currency || ')' else '' end
              || case when v_unassigned > 0 then '; ' || v_unassigned || case when v_unassigned = 1 then ' employee has' else ' employees have' end || ' no legal entity and ' || case when v_unassigned = 1 then 'is' else 'are' end || ' not in this run' else '' end,
      updated_at = now()
  where run_id = v_run.run_id
  returning * into v_run;

  return v_run;
end;
$function$;

revoke all on function wfo.fn_wfo_generate_payroll_run_for_entity(bigint, date, uuid) from public, anon;
grant execute on function wfo.fn_wfo_generate_payroll_run_for_entity(bigint, date, uuid) to authenticated;

-- ───────────── 2. the old generator, same signature, becomes a wrapper ─────────────
CREATE OR REPLACE FUNCTION wfo.fn_wfo_generate_payroll_run(p_organization_id bigint, p_payroll_month date)
 RETURNS wfo.wfo_payroll_run
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_n      integer;
  v_entity uuid;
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
  -- File 74: the old signature stays (nothing else is dropped or duplicated). It works only when the organization has exactly ONE active legal entity.
  select count(*), (array_agg(le.id))[1] into v_n, v_entity from mfin.legal_entity le
   where le.organization_id = p_organization_id and upper(le.status) = 'ACTIVE';
  if v_n <> 1 then
    raise exception 'Choose a legal entity for this run.' using errcode = '23514';
  end if;
  return wfo.fn_wfo_generate_payroll_run_for_entity(p_organization_id, p_payroll_month, v_entity);
end;
$function$;

-- ───────────── 3. the approve guard (one added check) ─────────────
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
  v_entity uuid;
begin
  select organization_id, status, run_by_auth_user_id, legal_entity_uuid into v_org, v_status, v_runby, v_entity from wfo.wfo_payroll_run where run_id = p_run_id;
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
  -- File 74: posting, currency and the entity-currency trigger all depend on the run carrying its legal entity. A run with none cannot be approved (no function tags it afterwards: it would have to rewrite locked lines).
  if v_entity is null then
    raise exception 'This run has no legal entity. Cancel it and generate it again for a legal entity.' using errcode = '23514';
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

-- ───────────── 4. readiness (keys added only) ─────────────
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
  v_entities jsonb;
  v_noent    integer;
  v_ccy_mis  integer;
  v_cfg_unread integer;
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
           'has_pay', x.has_pay, 'gross_monthly', x.gross, 'has_bank', x.has_bank, 'has_tax', x.has_tax, 'has_entity', x.has_entity,
           'ready', (x.has_pay and x.has_bank and x.has_tax), 'will_be_in_run', x.has_pay,
           'issues', to_jsonb(array_remove(array[case when not x.has_pay then 'No pay set' end, case when not x.has_bank then 'No bank account' end, case when not x.has_tax then 'No tax profile' end], null))
         ) order by x.employee_number), '[]'::jsonb) into v_people
  from (
    select e.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name) as display_name,
           coalesce(pay.has_pay, false) as has_pay, coalesce(pay.gross, 0) as gross,
           exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = e.employee_id and b.status) as has_bank,
           exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = e.employee_id and t.status) as has_tax,
           e.legal_entity_uuid is not null as has_entity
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

  -- File 74: new checks. Keys are only ADDED; no existing key changes (the screens keep working).
  select count(*) into v_noent from wfo.wfo_employee e
   where e.organization_id = p_organization_id and e.employment_status = 'active' and e.legal_entity_uuid is null;

  select count(*) into v_ccy_mis from wfo.wfo_employee e join mfin.legal_entity le on le.id = e.legal_entity_uuid
   where e.organization_id = p_organization_id and e.employment_status = 'active'
     and exists (select 1 from wfo.wfo_employee_compensation c
                 where c.employee_id = e.employee_id and c.organization_id = p_organization_id and c.status = true
                   and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
                   and nullif(btrim(c.currency_code), '') is not null and btrim(c.currency_code) <> btrim(le.functional_currency_code))
     and not exists (select 1 from wfo.wfo_employee_compensation c
                 where c.employee_id = e.employee_id and c.organization_id = p_organization_id and c.status = true
                   and c.effective_from <= v_end and (c.effective_to is null or c.effective_to >= v_start)
                   and (nullif(btrim(c.currency_code), '') is null or btrim(c.currency_code) = btrim(le.functional_currency_code)));

  select count(*) into v_cfg_unread from wfo.wfo_payroll_component_config cc
   where cc.organization_id = p_organization_id and cc.is_active = true and cc.component_category not in ('earning', 'deduction');

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', le.id, 'code', le.legal_entity_code, 'name', le.legal_name, 'currency_code', btrim(le.functional_currency_code),
           'active_employees', (select count(*) from wfo.wfo_employee e where e.organization_id = p_organization_id and e.employment_status = 'active' and e.legal_entity_uuid = le.id),
           'has_primary_book', exists (select 1 from mfin.accounting_book b where b.legal_entity_id = le.id and b.book_type = 'PRIMARY' and b.status = 'ACTIVE'),
           'account_map_ready', not exists (select 1 from mfin.payroll_account_role pr where pr.is_required
                                             and not exists (select 1 from mfin.payroll_account_map m where m.legal_entity_id = le.id and m.role_code = pr.role_code and m.status = 'ACTIVE')),
           'has_bank_ledger_account', exists (select 1 from mfin.bank_account ba where ba.legal_entity_id = le.id and ba.gl_account_id is not null)
         ) order by le.legal_entity_code), '[]'::jsonb) into v_entities
  from mfin.legal_entity le where le.organization_id = p_organization_id and upper(le.status) = 'ACTIVE';

  return jsonb_build_object('organization_id', p_organization_id, 'payroll_month', p_payroll_month, 'currency_code', v_currency, 'existing_run', v_run, 'people', v_people,
                            'employees_without_entity', v_noent, 'entities', v_entities, 'compensation_currency_mismatch', v_ccy_mis, 'config_rows_not_generated', v_cfg_unread);
end
$function$;

-- ───────────── 5. one run per organization, entity and month; a new run must carry its entity ─────────────
create unique index wfo_payroll_run_entity_month_uq on wfo.wfo_payroll_run (organization_id, legal_entity_uuid, payroll_month)
  where status <> 'cancelled' and legal_entity_uuid is not null;

-- An INSERT trigger, not a CHECK: a check would also fail every later UPDATE of a legacy row (a status change, a publish).
create function wfo.fn_wfo_require_run_entity() returns trigger
language plpgsql set search_path to 'wfo', 'pg_temp' as $f$
begin
  if new.legal_entity_uuid is null and new.status is distinct from 'cancelled' then
    raise exception 'A payroll run needs a legal entity. Generate the run for a legal entity.' using errcode = '23514';
  end if;
  return new;
end
$f$;
revoke all on function wfo.fn_wfo_require_run_entity() from public, anon, authenticated;
create trigger trg_wfo_20_run_entity_required before insert on wfo.wfo_payroll_run for each row execute function wfo.fn_wfo_require_run_entity();

do $postcheck$
begin
  if has_function_privilege('anon', 'wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)', 'execute') then
    raise exception 'PAY74_POSTCHECK: anon can execute the new generator. Rolling back.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)', 'execute') then
    raise exception 'PAY74_POSTCHECK: authenticated cannot execute the new generator. Rolling back.';
  end if;
  if (select count(*) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_wfo_generate_payroll_run','fn_wfo_generate_payroll_run_for_entity','fn_wfo_approve_payroll_run','fn_payroll_readiness')
        and p.prosecdef and p.proconfig @> array['search_path=wfo, pg_temp']) <> 4 then
    raise exception 'PAY74_POSTCHECK: a replaced or new function lost SECURITY DEFINER or its search_path. Rolling back.';
  end if;
  if (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_wfo_generate_payroll_run') <> 1 then
    raise exception 'PAY74_POSTCHECK: fn_wfo_generate_payroll_run now has an overload. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'fn_wfo_generate_payroll_run') = '779982c5e2744b08234e565dd194149d' then
    raise exception 'PAY74_POSTCHECK: the old generator was not replaced. Rolling back.';
  end if;
  if (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and not tgisinternal and tgname = 'trg_wfo_20_run_entity_required') <> 1 then
    raise exception 'PAY74_POSTCHECK: the entity-required trigger is missing. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261119074000', 'payroll_run_legal_entity');

commit;

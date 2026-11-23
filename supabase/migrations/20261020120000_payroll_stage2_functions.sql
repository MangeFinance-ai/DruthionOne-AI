-- PROPOSED -- NOT APPLIED. Payroll build, file 13: the payroll functions. Rewrite of the drafted Stage 2 file.
--
-- Fixes against the earlier draft (each verified against the live CHECK constraints in
-- supabase/wfo-timesheets/discovery-output/discovery-all.csv, not assumed):
--   (a) pg_advisory_xact_lock(bigint, bigint) does not exist -> single-bigint form with
--       hashtextextended('payroll_run:' || org || ':' || month, 0).
--   (b) wfo_payslip_earning.source / wfo_payslip_deduction.source allow only 'auto' and 'manual';
--       the draft wrote 'config'. Generated lines are 'auto'; edited or added lines are 'manual'.
--   (c) The draft read only compensation_type 'basic_salary'. Live data uses 'basic', 'hra',
--       'transport_allowance', 'other_allowance' and 'wellbeing_subsidy'; every compensation row
--       becomes an earning line.
--   (d) approve now refuses the user who generated the run (wfo_payroll_run.run_by_auth_user_id),
--       ORG_ADMIN included.
--   (e) The published snapshot carries the whole payslip (version 1). The header (company name,
--       address, registration, logo, footer) is NOT frozen: the template picked at download supplies it.
-- NO new columns on any table. The wellbeing subsidy is an ordinary earning line (earning_type
-- 'allowance'): gross = sum of all earning lines; net = gross - employee-borne deductions;
-- employer-borne deductions print but never reduce net.
--
-- Contents: 3 internal helpers (granted to no one) + 12 granted functions, all SECURITY DEFINER with a
-- fixed search_path, executable by authenticated only. Each granted function re-checks the active
-- session, admin.fn_session_must_change_password(), admin.fn_caller_organization_id() and the
-- MFIN_MONTHLY_PAYROLL privilege through admin.fn_has_interface_privilege_in_org.
--   fn_wfo_generate_payroll_run  CREATE     fn_wfo_cancel_payroll_run   DELETE
--   fn_wfo_payroll_runs          READ       fn_wfo_payroll_run_detail   READ
--   fn_wfo_payslip_detail        READ       fn_wfo_set_payslip_line     UPDATE
--   fn_wfo_add_payslip_line      UPDATE     fn_wfo_remove_payslip_line  UPDATE
--   fn_wfo_approve_payslip       APPROVE    fn_wfo_publish_payslip      PUBLISH
--   fn_wfo_approve_payroll_run   APPROVE    fn_wfo_publish_payroll_run  PUBLISH
-- Run status: draft -> processing (every payslip approved) -> processed (every payslip published).
--
-- Lives outside supabase/migrations/ until the owner says 'applied'; an identical copy sits at
-- supabase/migrations/20261020120000_payroll_stage2_functions.sql.
-- Records itself in supabase_migrations.schema_migrations as 20261020120000.

begin;

do $preflight$
declare
  v_code text;
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and status = true) then
    raise exception 'PAYROLL_STAGE2_DRIFT: MFIN_MONTHLY_PAYROLL is missing or inactive (apply file 12 first). Nothing was changed.';
  end if;
  foreach v_code in array array['CREATE','READ','UPDATE','DELETE','APPROVE','PUBLISH'] loop
    if not exists (select 1 from admin.privilege where privilege_code = v_code and status = true) then
      raise exception 'PAYROLL_STAGE2_DRIFT: privilege % is missing or inactive. Nothing was changed.', v_code;
    end if;
  end loop;
  foreach v_code in array array['wfo.wfo_payroll_run','wfo.wfo_payslip','wfo.wfo_payslip_earning','wfo.wfo_payslip_deduction',
                                'wfo.wfo_payroll_component_config','wfo.wfo_employee_compensation','wfo.wfo_employee','supabase_migrations.schema_migrations'] loop
    if to_regclass(v_code) is null then
      raise exception 'PAYROLL_STAGE2_DRIFT: table % is missing. Nothing was changed.', v_code;
    end if;
  end loop;
  if to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'PAYROLL_STAGE2_DRIFT: an admin guard function is missing. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc where pronamespace = 'wfo'::regnamespace and proname in (
       'fn_wfo_generate_payroll_run','fn_wfo_cancel_payroll_run','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail',
       'fn_wfo_payslip_detail','fn_wfo_set_payslip_line','fn_wfo_add_payslip_line','fn_wfo_remove_payslip_line',
       'fn_wfo_approve_payslip','fn_wfo_publish_payslip','fn_wfo_approve_payroll_run','fn_wfo_publish_payroll_run',
       'fn_payslip_recalc','fn_payslip_publish_core','fn_payroll_run_roll_status')) then
    raise exception 'PAYROLL_STAGE2_DRIFT: one of these functions already exists. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261020120000') then
    raise exception 'PAYROLL_STAGE2_DRIFT: ledger row 20261020120000 already exists. Nothing was changed.';
  end if;
end $preflight$;

-- ════════════════════════════════════════════════════════════════════════════════
-- INTERNAL HELPERS (no grant to anyone)
-- ════════════════════════════════════════════════════════════════════════════════

-- Recalculate one payslip: refresh auto percentage deductions, then totals, then the run totals.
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
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payslip_recalc(uuid) FROM PUBLIC, anon, authenticated;

-- Move a run draft -> processing -> processed from its payslips' statuses.
CREATE OR REPLACE FUNCTION wfo.fn_payroll_run_roll_status(p_run_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_status text;
  v_total  integer;
  v_draft  integer;
  v_pub    integer;
begin
  select status into v_status from wfo.wfo_payroll_run where run_id = p_run_id;
  if v_status is null or v_status not in ('draft', 'processing') then return; end if;
  select count(*), count(*) filter (where status = 'draft'), count(*) filter (where status = 'published')
    into v_total, v_draft, v_pub
  from wfo.wfo_payslip where run_id = p_run_id;
  if v_total = 0 then return; end if;
  if v_pub = v_total then
    update wfo.wfo_payroll_run
    set status = 'processed', published_at = coalesce(published_at, now()),
        published_by_auth_user_id = coalesce(published_by_auth_user_id, auth.uid()), updated_at = now()
    where run_id = p_run_id;
  elsif v_draft = 0 then
    update wfo.wfo_payroll_run
    set status = 'processing', approved_at = coalesce(approved_at, now()),
        approved_by_auth_user_id = coalesce(approved_by_auth_user_id, auth.uid()), updated_at = now()
    where run_id = p_run_id;
  end if;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payroll_run_roll_status(uuid) FROM PUBLIC, anon, authenticated;

-- Publish one approved payslip: freeze the snapshot (version 1) and stamp who/when.
CREATE OR REPLACE FUNCTION wfo.fn_payslip_publish_core(p_payslip_id uuid)
RETURNS wfo.wfo_payslip
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_p        wfo.wfo_payslip;
  v_snapshot jsonb;
  v_row      wfo.wfo_payslip;
begin
  select * into v_p from wfo.wfo_payslip where payslip_id = p_payslip_id;

  select jsonb_build_object(
    'version', 1,
    'employee', jsonb_build_object('id', e.employee_id, 'name', trim(e.first_name || ' ' || e.last_name), 'number', e.employee_number),
    'organization_name', o.organization_name,
    'period', jsonb_build_object('start', v_p.period_start, 'end', v_p.period_end),
    'currency', v_p.currency_code,
    'paid_days', (v_p.period_end - v_p.period_start + 1),
    'lop_days', 0,
    'earnings', coalesce((
      select jsonb_agg(jsonb_build_object('label', x.component_label, 'type', x.earning_type, 'amount', x.amount, 'source', x.source)
                       order by x.display_order, x.component_label)
      from wfo.wfo_payslip_earning x where x.payslip_id = p_payslip_id), '[]'::jsonb),
    'deductions', coalesce((
      select jsonb_agg(jsonb_build_object('label', d.component_label, 'type', d.deduction_type, 'amount', d.amount,
                                          'borne_by', d.borne_by, 'show_on_payslip', d.show_on_payslip)
                       order by d.display_order, d.component_label)
      from wfo.wfo_payslip_deduction d where d.payslip_id = p_payslip_id), '[]'::jsonb),
    'totals', jsonb_build_object('gross', v_p.gross_pay, 'total_deductions', v_p.total_deductions, 'net', v_p.net_pay),
    'remarks', null,
    'published_at', now(),
    'published_by', auth.uid()
  ) into v_snapshot
  from wfo.wfo_employee e
  join admin.organization o on o.organization_id = v_p.organization_id
  where e.employee_id = v_p.employee_id;

  update wfo.wfo_payslip
  set status = 'published', snapshot_json = v_snapshot,
      published_at = now(), published_by_auth_user_id = auth.uid(),
      gross_pay_inr = case when currency_code = 'INR' then gross_pay end,
      total_deductions_inr = case when currency_code = 'INR' then total_deductions end,
      net_pay_inr = case when currency_code = 'INR' then net_pay end
  where payslip_id = p_payslip_id
  returning * into v_row;

  return v_row;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_payslip_publish_core(uuid) FROM PUBLIC, anon, authenticated;

-- ════════════════════════════════════════════════════════════════════════════════
-- THE 12 GRANTED FUNCTIONS
-- ════════════════════════════════════════════════════════════════════════════════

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
REVOKE ALL ON FUNCTION wfo.fn_wfo_generate_payroll_run(bigint, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_generate_payroll_run(bigint, date) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_cancel_payroll_run(p_run_id uuid)
RETURNS wfo.wfo_payroll_run
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_runby uuid;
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
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'DELETE') then
    raise exception 'You do not have DELETE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'draft' then
    raise exception 'Only a draft run can be cancelled (this run is %).', v_status using errcode = '23514';
  end if;
  if exists (select 1 from wfo.wfo_payslip where run_id = p_run_id and status <> 'draft') then
    raise exception 'A run with approved or published payslips cannot be cancelled.' using errcode = '23514';
  end if;
  -- Lines first, while their parent payslips still exist, so the lock trigger sees a draft parent.
  delete from wfo.wfo_payslip_earning where payslip_id in (select payslip_id from wfo.wfo_payslip where run_id = p_run_id);
  delete from wfo.wfo_payslip_deduction where payslip_id in (select payslip_id from wfo.wfo_payslip where run_id = p_run_id);
  delete from wfo.wfo_payslip where run_id = p_run_id;
  update wfo.wfo_payroll_run
  set status = 'cancelled', total_gross = 0, total_deductions = 0, total_net = 0, employee_count = 0, updated_at = now()
  where run_id = p_run_id
  returning * into v_run;
  return v_run;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_cancel_payroll_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_cancel_payroll_run(uuid) TO authenticated;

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
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_payroll_runs(bigint) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_payroll_runs(bigint) TO authenticated;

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
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_payroll_run_detail(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_payroll_run_detail(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_payslip_detail(p_payslip_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_run_id uuid;
  v_runby uuid;
begin
  select p.organization_id, p.status, p.run_id, r.run_by_auth_user_id into v_org, v_status, v_run_id, v_runby
  from wfo.wfo_payslip p left join wfo.wfo_payroll_run r on r.run_id = p.run_id where p.payslip_id = p_payslip_id;
  if not found then raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002'; end if;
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
    'payslip', (select jsonb_build_object(
        'payslip_id', p.payslip_id, 'organization_id', p.organization_id, 'employee_id', p.employee_id, 'run_id', p.run_id,
        'employee_name', trim(e.first_name || ' ' || e.last_name), 'employee_number', e.employee_number,
        'period_start', p.period_start, 'period_end', p.period_end, 'currency_code', p.currency_code,
        'gross_pay', p.gross_pay, 'total_deductions', p.total_deductions, 'net_pay', p.net_pay, 'status', p.status,
        'approved_at', p.approved_at, 'approved_by_auth_user_id', p.approved_by_auth_user_id,
        'published_at', p.published_at, 'published_by_auth_user_id', p.published_by_auth_user_id,
        'run_by_auth_user_id', v_runby)
      from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id where p.payslip_id = p_payslip_id),
    'earnings', coalesce((
      select jsonb_agg(jsonb_build_object(
        'line_id', x.earning_id, 'type', x.earning_type, 'label', x.component_label, 'description', x.description,
        'calculation_method', x.calculation_method, 'base_amount', x.base_amount, 'percentage', x.percentage,
        'amount', x.amount, 'source', x.source, 'display_order', x.display_order) order by x.display_order, x.component_label)
      from wfo.wfo_payslip_earning x where x.payslip_id = p_payslip_id), '[]'::jsonb),
    'deductions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'line_id', d.deduction_id, 'type', d.deduction_type, 'label', d.component_label, 'description', d.description,
        'calculation_method', d.calculation_method, 'base_amount', d.base_amount, 'percentage', d.percentage,
        'amount', d.amount, 'borne_by', d.borne_by, 'show_on_payslip', d.show_on_payslip, 'is_statutory', d.is_statutory,
        'statutory_code', d.statutory_code, 'source', d.source, 'display_order', d.display_order)
        order by d.display_order, d.component_label)
      from wfo.wfo_payslip_deduction d where d.payslip_id = p_payslip_id), '[]'::jsonb));
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_payslip_detail(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_payslip_detail(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_set_payslip_line(p_kind text, p_line_id uuid, p_amount numeric)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_payslip uuid;
begin
  if p_kind not in ('earning', 'deduction') then
    raise exception 'p_kind must be earning or deduction.' using errcode = '23514';
  end if;
  if p_kind = 'earning' then
    select l.payslip_id into v_payslip from wfo.wfo_payslip_earning l where l.earning_id = p_line_id;
  else
    select l.payslip_id into v_payslip from wfo.wfo_payslip_deduction l where l.deduction_id = p_line_id;
  end if;
  if v_payslip is null then raise exception 'Payslip line % does not exist.', p_line_id using errcode = 'P0002'; end if;
  select organization_id, status into v_org, v_status from wfo.wfo_payslip where payslip_id = v_payslip;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'draft' then
    raise exception 'Only a draft payslip can be edited (this one is %).', v_status using errcode = '23514';
  end if;
  if p_amount is null or p_amount < 0 then
    raise exception 'Amount must be zero or more.' using errcode = '23514';
  end if;
  if p_kind = 'earning' then
    update wfo.wfo_payslip_earning set amount = round(p_amount, 2), source = 'manual', updated_at = now() where earning_id = p_line_id;
  else
    update wfo.wfo_payslip_deduction set amount = round(p_amount, 2), source = 'manual', updated_at = now() where deduction_id = p_line_id;
  end if;
  perform wfo.fn_payslip_recalc(v_payslip);
  return (select to_jsonb(p) - 'snapshot_json' - 'earnings_breakdown' - 'deductions_breakdown' from wfo.wfo_payslip p where p.payslip_id = v_payslip);
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_set_payslip_line(text, uuid, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_set_payslip_line(text, uuid, numeric) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_add_payslip_line(p_payslip_id uuid, p_kind text, p_type text, p_label text, p_amount numeric)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_cur text;
  v_label text;
begin
  select organization_id, status, currency_code into v_org, v_status, v_cur from wfo.wfo_payslip where payslip_id = p_payslip_id;
  if not found then raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002'; end if;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'draft' then
    raise exception 'Only a draft payslip can be edited (this one is %).', v_status using errcode = '23514';
  end if;
  v_label := trim(coalesce(p_label, ''));
  if v_label = '' then raise exception 'A line needs a label.' using errcode = '23514'; end if;
  if p_amount is null or p_amount < 0 then raise exception 'Amount must be zero or more.' using errcode = '23514'; end if;
  if p_kind = 'earning' then
    if p_type is null or p_type not in ('basic', 'hra', 'allowance', 'bonus', 'other') then
      raise exception 'Earning type must be one of basic, hra, allowance, bonus, other.' using errcode = '23514';
    end if;
    insert into wfo.wfo_payslip_earning (payslip_id, organization_id, earning_type, component_label, calculation_method,
                                         amount, currency_code, source, display_order, is_locked)
    select p_payslip_id, v_org, p_type, v_label, 'manual', round(p_amount, 2), v_cur, 'manual',
           coalesce(max(display_order), 0) + 1, false
    from wfo.wfo_payslip_earning where payslip_id = p_payslip_id;
  elsif p_kind = 'deduction' then
    if p_type is null or p_type not in ('pf_employee', 'pf_employer', 'pt', 'tds', 'advance', 'loan', 'other') then
      raise exception 'Deduction type must be one of pf_employee, pf_employer, pt, tds, advance, loan, other.' using errcode = '23514';
    end if;
    insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, deduction_type, component_label, calculation_method,
                                           amount, currency_code, borne_by, show_on_payslip, is_statutory, source, display_order, is_locked)
    select p_payslip_id, v_org, p_type, v_label, 'manual', round(p_amount, 2), v_cur,
           case when p_type = 'pf_employer' then 'employer' else 'employee' end, true, false, 'manual',
           coalesce(max(display_order), 0) + 1, false
    from wfo.wfo_payslip_deduction where payslip_id = p_payslip_id;
  else
    raise exception 'p_kind must be earning or deduction.' using errcode = '23514';
  end if;
  perform wfo.fn_payslip_recalc(p_payslip_id);
  return (select to_jsonb(p) - 'snapshot_json' - 'earnings_breakdown' - 'deductions_breakdown' from wfo.wfo_payslip p where p.payslip_id = p_payslip_id);
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_add_payslip_line(uuid, text, text, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_add_payslip_line(uuid, text, text, text, numeric) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_remove_payslip_line(p_kind text, p_line_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_payslip uuid;
begin
  if p_kind not in ('earning', 'deduction') then
    raise exception 'p_kind must be earning or deduction.' using errcode = '23514';
  end if;
  if p_kind = 'earning' then
    select l.payslip_id into v_payslip from wfo.wfo_payslip_earning l where l.earning_id = p_line_id;
  else
    select l.payslip_id into v_payslip from wfo.wfo_payslip_deduction l where l.deduction_id = p_line_id;
  end if;
  if v_payslip is null then raise exception 'Payslip line % does not exist.', p_line_id using errcode = 'P0002'; end if;
  select organization_id, status into v_org, v_status from wfo.wfo_payslip where payslip_id = v_payslip;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'draft' then
    raise exception 'Only a draft payslip can be edited (this one is %).', v_status using errcode = '23514';
  end if;
  if p_kind = 'earning' then
    delete from wfo.wfo_payslip_earning where earning_id = p_line_id and source = 'manual';
  else
    delete from wfo.wfo_payslip_deduction where deduction_id = p_line_id and source = 'manual';
  end if;
  if not found then
    raise exception 'Only a manual line can be removed.' using errcode = '23514';
  end if;
  perform wfo.fn_payslip_recalc(v_payslip);
  return (select to_jsonb(p) - 'snapshot_json' - 'earnings_breakdown' - 'deductions_breakdown' from wfo.wfo_payslip p where p.payslip_id = v_payslip);
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_remove_payslip_line(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_remove_payslip_line(text, uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_approve_payslip(p_payslip_id uuid)
RETURNS wfo.wfo_payslip
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_run_id uuid;
  v_runby uuid;
  v_row wfo.wfo_payslip;
begin
  select p.organization_id, p.status, p.run_id, r.run_by_auth_user_id into v_org, v_status, v_run_id, v_runby
  from wfo.wfo_payslip p left join wfo.wfo_payroll_run r on r.run_id = p.run_id where p.payslip_id = p_payslip_id;
  if not found then raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002'; end if;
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
    raise exception 'Payslip % is % and cannot be approved; only a draft payslip can be.', p_payslip_id, v_status using errcode = '23514';
  end if;
  if v_runby is not null and v_runby = auth.uid() then
    raise exception 'You generated this run, so someone else must approve it.' using errcode = '42501';
  end if;
  update wfo.wfo_payslip set status = 'approved', approved_by_auth_user_id = auth.uid(), approved_at = now()
  where payslip_id = p_payslip_id returning * into v_row;
  if v_run_id is not null then perform wfo.fn_payroll_run_roll_status(v_run_id); end if;
  return v_row;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_approve_payslip(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_approve_payslip(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_publish_payslip(p_payslip_id uuid)
RETURNS wfo.wfo_payslip
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_run_id uuid;
  v_runby uuid;
  v_row wfo.wfo_payslip;
begin
  select p.organization_id, p.status, p.run_id, r.run_by_auth_user_id into v_org, v_status, v_run_id, v_runby
  from wfo.wfo_payslip p left join wfo.wfo_payroll_run r on r.run_id = p.run_id where p.payslip_id = p_payslip_id;
  if not found then raise exception 'Payslip % does not exist.', p_payslip_id using errcode = 'P0002'; end if;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'PUBLISH') then
    raise exception 'You do not have PUBLISH permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status <> 'approved' then
    raise exception 'Payslip % is % and cannot be published; only an approved payslip can be.', p_payslip_id, v_status using errcode = '23514';
  end if;
  v_row := wfo.fn_payslip_publish_core(p_payslip_id);
  if v_run_id is not null then perform wfo.fn_payroll_run_roll_status(v_run_id); end if;
  return v_row;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_publish_payslip(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_publish_payslip(uuid) TO authenticated;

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
  if v_runby is not null and v_runby = auth.uid() then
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
REVOKE ALL ON FUNCTION wfo.fn_wfo_approve_payroll_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_approve_payroll_run(uuid) TO authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_publish_payroll_run(p_run_id uuid)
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
  v_id uuid;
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
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'PUBLISH') then
    raise exception 'You do not have PUBLISH permission on Monthly Payroll.' using errcode = '42501';
  end if;

  if v_status not in ('draft', 'processing') then
    raise exception 'Run is % and cannot be published.', v_status using errcode = '23514';
  end if;
  if exists (select 1 from wfo.wfo_payslip where run_id = p_run_id and status = 'draft') then
    raise exception 'Every payslip must be approved before the run can be published.' using errcode = '23514';
  end if;
  v_n := 0;
  for v_id in select payslip_id from wfo.wfo_payslip where run_id = p_run_id and status = 'approved' order by payslip_id loop
    perform wfo.fn_payslip_publish_core(v_id);
    v_n := v_n + 1;
  end loop;
  if v_n = 0 then
    raise exception 'There is no approved payslip to publish.' using errcode = '23514';
  end if;
  update wfo.wfo_payroll_run
  set status = 'processed', published_at = now(), published_by_auth_user_id = auth.uid(), updated_at = now()
  where run_id = p_run_id returning * into v_run;
  return v_run;
end;
$function$;
REVOKE ALL ON FUNCTION wfo.fn_wfo_publish_payroll_run(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION wfo.fn_wfo_publish_payroll_run(uuid) TO authenticated;

do $postcheck$
begin
  if (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in (
        'fn_wfo_generate_payroll_run','fn_wfo_cancel_payroll_run','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail',
        'fn_wfo_payslip_detail','fn_wfo_set_payslip_line','fn_wfo_add_payslip_line','fn_wfo_remove_payslip_line',
        'fn_wfo_approve_payslip','fn_wfo_publish_payslip','fn_wfo_approve_payroll_run','fn_wfo_publish_payroll_run')) <> 12 then
    raise exception 'PAYROLL_STAGE2_DRIFT: postcheck failed, expected 12 granted payroll functions.';
  end if;
  if exists (select 1 from pg_proc p where p.pronamespace = 'wfo'::regnamespace
             and p.proname in ('fn_wfo_generate_payroll_run','fn_wfo_cancel_payroll_run','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail',
                               'fn_wfo_payslip_detail','fn_wfo_set_payslip_line','fn_wfo_add_payslip_line','fn_wfo_remove_payslip_line',
                               'fn_wfo_approve_payslip','fn_wfo_publish_payslip','fn_wfo_approve_payroll_run','fn_wfo_publish_payroll_run',
                               'fn_payslip_recalc','fn_payslip_publish_core','fn_payroll_run_roll_status')
             and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('public', p.oid, 'execute'))) then
    raise exception 'PAYROLL_STAGE2_DRIFT: postcheck failed, anon or PUBLIC can execute a payroll function.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261020120000', 'payroll_stage2_functions');

commit;

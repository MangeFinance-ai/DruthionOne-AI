-- PROPOSED -- NOT APPLIED. Payroll program, file 54 (checklist C17): the Employment & Benefits functions, ONE pay-writing function, and the item 12 fix.
-- Requirement IDs: EP-02, EP-03, EP-04, EP-05, CMP-05, CMP-06, DASH-02, DASH-03, LV-01 (read). Records itself in supabase_migrations.schema_migrations as 20261112230000 (name profile_functions).
-- Apply AFTER files 41, 42 and 43. Apply BEFORE the app deploy (the app calls these); file 56 (interfaces and grants) is applied AFTER the deploy, so until it is applied every block of the summary reads 'hidden' for everyone
-- except a person looking at their own record where they also hold READ on the My Profile tab. Nothing here grants a role anything.
--
-- WHAT IT ADDS (all SECURITY DEFINER, fixed search_path, EXECUTE to authenticated only, session / organization / privilege rechecked inside):
--   wfo.fn_wfo_current_pay_lines(uuid, date)                internal helper (no role can execute it): the LATEST row per compensation type that applies on a date. One definition of "current pay".
--   wfo.fn_profile_completion(bigint, uuid)                 percent, each item, and what is missing with the section that fixes it, from wfo_profile_completion_policy (file 42), or the built-in default of seven items when the
--                                                           organization has no policy rows. An item the database cannot yet compute (emergency_contact) is reported 'not_tracked' and left out of the percent.
--   wfo.fn_employee_benefits_summary(bigint, uuid)          ONE call for the tab: employee, legal entity and currency, then compensation, leave, bank and tax blocks, then completion. A block the caller may not read is
--                                                           {"status":"hidden"}, never an error for the whole tab. Bank and tax come back masked (last four only); ciphertext never leaves the database.
--   wfo.fn_employee_compensation_get(bigint, uuid, date)    the current earnings (latest row per type), and the organization's deduction and employer-contribution components as catalog entries.
--                                                           Amounts of rule-based deductions are NOT computed here: calc_status is 'unavailable' until the calculation engine (file 51, C14) exists.
--   wfo.fn_employee_compensation_save(bigint, uuid, jsonb, date, text)   THE pay-writing function. Effective-dated, a reason is required, a person cannot change their own pay (42501), an effective date inside a period whose
--                                                           payslip is approved or published is refused (23514, with the period named), the currency is the person's legal entity's (else the organization's) and is NEVER defaulted to USD.
--   wfo.fn_employee_compensation_history(bigint, uuid)      the pay history of file 43, newest first.
--   wfo.fn_compensation_dashboard(bigint, uuid)             counts and lists for the Compensation Dashboard (contractors are left out: they never enter a salary run).
-- REPLACED (behind an md5 guard on the stored body): 
--   wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb)   ROUTED. It keeps its signature (the old screen and the future request portal call it unchanged) and now only calls fn_employee_compensation_save, so there is one
--                                                           implementation. Its body from file 27 (20261102100000) has md5 94706d19e087a09a462b494f5964ec9a.
--   wfo.fn_wfo_employee_pay_status(bigint)                  ITEM 12. Gross is the sum of the LATEST row per type (an old open row no longer doubles it) and the tax profile joined is the one in force today (file 42 allows
--                                                           history rows, so the old join would have listed an employee once per row). Same signature and columns. Its body from file 27 has md5 9612a7e0507a0a31eeae687a82a8ec91.
-- TRANSITION: until file 51 the compensation types accepted are the six the old function accepted (basic, hra, transport_allowance, other_allowance, wellbeing_subsidy, bonus) PLUS any active catalog entry (file 43) in an earning-type
--   category whose component_type or lower-cased code equals the type. The list is kept so no screen breaks; C12 seeds the catalog and the list is then retired.
-- LEAVE: the summary reports whether a leave policy applies (a wfo_leave_policy row for the organization whose employment type is empty or equals the person's, in force today). There is no per-employee policy assignment table
--   yet, so "assign a policy" and balances for ANOTHER person are not here (fn_my_leave_dashboard is self-only): recorded as a C20 prerequisite.
-- INTERFACE CODES USED: HR profile tabs WFO_HR_EMP_COMPENSATION (40), WFO_HR_EMP_BANK (41), WFO_HR_EMP_TAX (42; all three exist) and WFO_HR_EMP_LEAVE (43), WFO_HR_EMP_BENEFITS (44; created by file 56); My Profile tabs WFO_MY_COMP (60), WFO_MY_LEAVE_BAL (70), WFO_MY_BANK (80), WFO_MY_TAX (90), WFO_MY_BENEFITS (100; created by file 56), each read only and own record only; WFO_HR_COMPENSATION is the
--   read-only dashboard; pay writes stay on WFO_HR_EMP_COMPENSATION (133).
--
-- Errors: 28000 (session), 42501 (other organization, no privilege, own pay), 23514 (invalid input, approved period, no currency), P0002 (no such employee).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_md text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112230000') then
    raise exception 'C17_DRIFT: ledger row 20261112230000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112120000') then
    raise exception 'C17_DRIFT: file 43 (ledger 20261112120000) is not applied; apply files 41, 42 and 43 first. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_employee_compensation', 'wfo.wfo_employee_bank_account', 'wfo.wfo_employee_tax_profile', 'wfo.wfo_profile_completion_policy', 'wfo.wfo_compensation_change',
                              'wfo.wfo_payroll_component_config', 'wfo.wfo_leave_policy', 'wfo.wfo_payslip', 'wfo.wfo_payroll_run', 'wfo.wfo_department', 'admin.organization', 'mfin.legal_entity'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then raise exception 'C17_DRIFT: missing tables: %. Nothing was changed.', array_to_string(v_missing, ', '); end if;
  if to_regprocedure('wfo.fn_wfo_is_own_employee(uuid)') is null or to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'C17_DRIFT: a helper function is missing. Nothing was changed.';
  end if;
  select md5(prosrc) into v_md from pg_proc where oid = to_regprocedure('wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)');
  if v_md is distinct from '94706d19e087a09a462b494f5964ec9a' then
    raise exception 'C17_DRIFT: the stored body of fn_wfo_set_employee_compensation is not the file-27 text (md5 %, expected 94706d19e087a09a462b494f5964ec9a). Send the live definition. Nothing was changed.', v_md;
  end if;
  select md5(prosrc) into v_md from pg_proc where oid = to_regprocedure('wfo.fn_wfo_employee_pay_status(bigint)');
  if v_md is distinct from '9612a7e0507a0a31eeae687a82a8ec91' then
    raise exception 'C17_DRIFT: the stored body of fn_wfo_employee_pay_status is not the file-27 text (md5 %, expected 9612a7e0507a0a31eeae687a82a8ec91). Send the live definition. Nothing was changed.', v_md;
  end if;
  if to_regprocedure('wfo.fn_profile_completion(bigint,uuid)') is not null or to_regprocedure('wfo.fn_employee_benefits_summary(bigint,uuid)') is not null
     or to_regprocedure('wfo.fn_employee_compensation_save(bigint,uuid,jsonb,date,text)') is not null or to_regprocedure('wfo.fn_compensation_dashboard(bigint,uuid)') is not null
     or to_regprocedure('wfo.fn_wfo_current_pay_lines(uuid,date)') is not null then
    raise exception 'C17_DRIFT: a function this file creates already exists. Nothing was changed.';
  end if;
end $preflight$;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- Helper: the current pay lines (latest row per type that applies on a date). No role can execute it; the functions below call it as the owner.
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_current_pay_lines(p_employee_id uuid, p_as_of date)
returns table (compensation_type text, amount numeric, currency_code text, effective_from date, frequency text)
language sql
stable
security definer
set search_path = wfo, pg_temp
as $fn$
  select distinct on (c.compensation_type) c.compensation_type, c.amount, c.currency_code::text, c.effective_from, c.frequency
    from wfo.wfo_employee_compensation c
   where c.employee_id = p_employee_id and c.status and c.effective_from <= p_as_of and (c.effective_to is null or c.effective_to >= p_as_of)
   order by c.compensation_type, c.effective_from desc
$fn$;
revoke all on function wfo.fn_wfo_current_pay_lines(uuid, date) from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_profile_completion
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_profile_completion(p_organization_id bigint, p_employee_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = wfo, admin, pg_temp
as $fn$
declare
  v_emp wfo.wfo_employee; v_self boolean; v_items jsonb := '[]'::jsonb; v_miss jsonb := '[]'::jsonb; v_done numeric := 0; v_total numeric := 0; r record; v_ok boolean; v_state text;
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
  select * into v_emp from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = p_organization_id;
  if not found then raise exception 'That employee does not exist in this organization.' using errcode = 'P0002'; end if;
  v_self := wfo.fn_wfo_is_own_employee(p_employee_id);
  if not v_self and not admin.fn_has_interface_privilege_in_org(p_organization_id,
       array['WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX', 'WFO_HR_EMP_BENEFITS', 'WFO_HR_EMPLOYEE'], 'READ') then
    raise exception 'You do not have READ permission on Employment and Benefits.' using errcode = '42501';
  end if;
  for r in
    select i.item_code, i.required, i.weight
      from (select p.item_code, p.required, p.weight from wfo.wfo_profile_completion_policy p where p.organization_id = p_organization_id and p.active
            union all
            select d.item_code, true, 1 from (values ('personal'), ('contact'), ('employment'), ('compensation'), ('leave_policy'), ('bank'), ('tax_profile')) d (item_code)
             where not exists (select 1 from wfo.wfo_profile_completion_policy p2 where p2.organization_id = p_organization_id and p2.active)) i
     order by array_position(array['personal', 'contact', 'employment', 'compensation', 'leave_policy', 'bank', 'tax_profile', 'emergency_contact'], i.item_code)
  loop
    v_state := 'tracked';
    v_ok := case r.item_code
      when 'personal' then nullif(btrim(coalesce(v_emp.first_name, '')), '') is not null and nullif(btrim(coalesce(v_emp.last_name, '')), '') is not null
      when 'contact' then nullif(btrim(coalesce(v_emp.work_email, '')), '') is not null
      when 'employment' then v_emp.hire_date is not null and nullif(btrim(coalesce(v_emp.employment_type, '')), '') is not null
      when 'compensation' then exists (select 1 from wfo.fn_wfo_current_pay_lines(p_employee_id, current_date) l where l.amount > 0)
      when 'leave_policy' then exists (select 1 from wfo.wfo_leave_policy lp where lp.organization_id = p_organization_id and (lp.employment_type is null or lp.employment_type = v_emp.employment_type)
                                          and lp.effective_from <= current_date and (lp.effective_to is null or lp.effective_to >= current_date))
      when 'bank' then exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = p_employee_id and b.status)
      when 'tax_profile' then exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = p_employee_id and t.status and t.effective_from <= current_date and (t.effective_to is null or t.effective_to >= current_date))
      else null end;
    if v_ok is null then v_state := 'not_tracked'; end if;
    v_items := v_items || jsonb_build_array(jsonb_build_object('item_code', r.item_code, 'required', r.required, 'weight', r.weight, 'state', v_state, 'done', coalesce(v_ok, false),
      'label', case r.item_code when 'personal' then 'Personal details' when 'contact' then 'Contact details' when 'employment' then 'Employment' when 'compensation' then 'Compensation'
                 when 'leave_policy' then 'Leave policy' when 'bank' then 'Bank account' when 'tax_profile' then 'Tax profile' else initcap(replace(r.item_code, '_', ' ')) end,
      'section', case r.item_code when 'compensation' then 'compensation' when 'leave_policy' then 'leave' when 'bank' then 'bank' when 'tax_profile' then 'tax' else null end));
    if r.required and v_state = 'tracked' then
      v_total := v_total + r.weight;
      if v_ok then v_done := v_done + r.weight;
      else v_miss := v_miss || jsonb_build_array(jsonb_build_object('item_code', r.item_code,
        'label', case r.item_code when 'personal' then 'Personal details' when 'contact' then 'Contact details' when 'employment' then 'Employment' when 'compensation' then 'Compensation'
                   when 'leave_policy' then 'Leave policy' when 'bank' then 'Bank account' when 'tax_profile' then 'Tax profile' else initcap(replace(r.item_code, '_', ' ')) end,
        'section', case r.item_code when 'compensation' then 'compensation' when 'leave_policy' then 'leave' when 'bank' then 'bank' when 'tax_profile' then 'tax' else null end));
      end if;
    end if;
  end loop;
  return jsonb_build_object('percent', case when v_total = 0 then 100 else round(100 * v_done / v_total) end, 'done', v_done, 'total', v_total, 'items', v_items, 'missing', v_miss);
end;
$fn$;
revoke all on function wfo.fn_profile_completion(bigint, uuid) from public, anon;
grant execute on function wfo.fn_profile_completion(bigint, uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_employee_benefits_summary
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_employee_benefits_summary(p_organization_id bigint, p_employee_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = wfo, mfin, admin, pg_temp
as $fn$
declare
  v_emp wfo.wfo_employee; v_self boolean; v_ent record; v_ccy text; v_org_ccy text; v_can_comp boolean; v_can_leave boolean; v_can_bank boolean; v_can_tax boolean;
  v_comp jsonb; v_leave jsonb; v_bank jsonb; v_tax jsonb; v_b wfo.wfo_employee_bank_account; v_t wfo.wfo_employee_tax_profile; v_gross numeric; v_basic numeric; v_n integer; v_from date; v_freq text; v_pol integer;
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
  select * into v_emp from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = p_organization_id;
  if not found then raise exception 'That employee does not exist in this organization.' using errcode = 'P0002'; end if;
  v_self := wfo.fn_wfo_is_own_employee(p_employee_id);
  v_can_comp := (v_self and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_MY_COMP'], 'READ')) or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_COMPENSATION'], 'READ');
  v_can_leave := (v_self and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_MY_LEAVE_BAL'], 'READ')) or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_LEAVE'], 'READ');
  v_can_bank := (v_self and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_MY_BANK'], 'READ')) or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_BANK'], 'READ');
  v_can_tax := (v_self and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_MY_TAX'], 'READ')) or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_TAX'], 'READ');
  if not (v_can_comp or v_can_leave or v_can_bank or v_can_tax or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_BENEFITS', 'WFO_HR_EMPLOYEE'], 'READ')) then
    raise exception 'You do not have READ permission on Employment and Benefits.' using errcode = '42501';
  end if;
  select le.id, le.legal_entity_code, le.functional_currency_code into v_ent from mfin.legal_entity le where le.id = v_emp.legal_entity_uuid;
  select nullif(btrim(o.currency_code), '') into v_org_ccy from admin.organization o where o.organization_id = p_organization_id;
  v_ccy := coalesce(nullif(btrim(v_ent.functional_currency_code), ''), v_org_ccy);   -- never a literal default

  if not v_can_comp then v_comp := jsonb_build_object('status', 'hidden');
  else
    select coalesce(sum(l.amount), 0), coalesce(sum(l.amount) filter (where l.compensation_type = 'basic'), 0), count(*) filter (where l.amount > 0), max(l.effective_from), max(l.frequency)
      into v_gross, v_basic, v_n, v_from, v_freq from wfo.fn_wfo_current_pay_lines(p_employee_id, current_date) l;
    v_comp := jsonb_build_object('status', case when v_n > 0 then 'complete' else 'missing' end, 'currency', v_ccy, 'frequency', v_freq, 'effective_from', v_from,
      'base', v_basic, 'recurring_allowances', v_gross - v_basic, 'gross_monthly', v_gross, 'lines', v_n, 'estimate', null, 'calc_status', 'unavailable');
  end if;
  if not v_can_leave then v_leave := jsonb_build_object('status', 'hidden');
  else
    select count(*) into v_pol from wfo.wfo_leave_policy lp where lp.organization_id = p_organization_id and (lp.employment_type is null or lp.employment_type = v_emp.employment_type)
       and lp.effective_from <= current_date and (lp.effective_to is null or lp.effective_to >= current_date);
    v_leave := jsonb_build_object('status', case when v_pol > 0 then 'complete' else 'missing' end, 'policies_applicable', v_pol, 'balances', null);
  end if;
  if not v_can_bank then v_bank := jsonb_build_object('status', 'hidden');
  else
    select * into v_b from wfo.wfo_employee_bank_account b where b.employee_id = p_employee_id and b.status;
    v_bank := case when v_b.bank_account_id is null then jsonb_build_object('status', 'missing')
      else jsonb_build_object('status', case when v_b.updated_at > now() - interval '14 days' then 'pending' else 'complete' end, 'country_code', v_b.country_code, 'bank_name', v_b.bank_name,
             'account_holder_name', v_b.account_holder_name, 'account_last4', v_b.account_last4, 'ifsc', v_b.ifsc, 'routing_last4', v_b.routing_last4, 'account_type', v_b.account_type, 'updated_at', v_b.updated_at) end;
  end if;
  if not v_can_tax then v_tax := jsonb_build_object('status', 'hidden');
  else
    select * into v_t from wfo.wfo_employee_tax_profile t where t.employee_id = p_employee_id and t.status and t.effective_from <= current_date and (t.effective_to is null or t.effective_to >= current_date)
      order by t.effective_from desc limit 1;
    v_tax := case when v_t.tax_profile_id is null then jsonb_build_object('status', 'missing')
      else jsonb_build_object('status', 'complete', 'country_code', v_t.country_code, 'effective_from', v_t.effective_from, 'effective_to', v_t.effective_to, 'tax_regime', v_t.tax_regime,
             'pan_last4', v_t.pan_last4, 'pf_eligible', v_t.pf_eligible, 'esi_eligible', v_t.esi_eligible, 'pt_state_code', v_t.pt_state_code, 'nps_opt_in', v_t.nps_opt_in,
             'filing_status', v_t.filing_status, 'w4_step2_multiple_jobs', v_t.w4_step2_multiple_jobs, 'w4_dependents_amount', v_t.w4_dependents_amount, 'w4_other_income', v_t.w4_other_income,
             'w4_deductions', v_t.w4_deductions, 'w4_extra_withholding', v_t.w4_extra_withholding, 'state_code', v_t.state_code, 'state_election_percent', v_t.state_election_percent) end;
  end if;
  return jsonb_build_object('employee', jsonb_build_object('employee_id', v_emp.employee_id, 'employee_number', v_emp.employee_number, 'name', btrim(v_emp.first_name || ' ' || v_emp.last_name),
           'employment_type', v_emp.employment_type, 'worker_type', v_emp.worker_type, 'legal_entity', case when v_ent.id is null then null else jsonb_build_object('id', v_ent.id, 'code', v_ent.legal_entity_code, 'currency', v_ent.functional_currency_code) end,
           'is_self', v_self),
         'compensation', v_comp, 'leave', v_leave, 'bank', v_bank, 'tax', v_tax, 'completion', wfo.fn_profile_completion(p_organization_id, p_employee_id));
end;
$fn$;
revoke all on function wfo.fn_employee_benefits_summary(bigint, uuid) from public, anon;
grant execute on function wfo.fn_employee_benefits_summary(bigint, uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_employee_compensation_get
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_employee_compensation_get(p_organization_id bigint, p_employee_id uuid, p_as_of date default current_date)
returns jsonb
language plpgsql
stable
security definer
set search_path = wfo, mfin, admin, pg_temp
as $fn$
declare v_emp wfo.wfo_employee; v_self boolean; v_ccy text; v_earn jsonb; v_ded jsonb; v_er jsonb;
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
  select * into v_emp from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = p_organization_id;
  if not found then raise exception 'That employee does not exist in this organization.' using errcode = 'P0002'; end if;
  v_self := wfo.fn_wfo_is_own_employee(p_employee_id);
  if not ((v_self and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_MY_COMP'], 'READ'))
          or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_COMPENSATION'], 'READ')) then
    raise exception 'You do not have READ permission on Compensation.' using errcode = '42501';
  end if;
  select coalesce(nullif(btrim(le.functional_currency_code), ''), nullif(btrim(o.currency_code), '')) into v_ccy
    from admin.organization o left join mfin.legal_entity le on le.id = v_emp.legal_entity_uuid where o.organization_id = p_organization_id;
  select coalesce(jsonb_agg(jsonb_build_object('component', l.compensation_type, 'amount', l.amount, 'currency_code', l.currency_code, 'frequency', l.frequency, 'effective_from', l.effective_from,
           'source', 'compensation') order by l.compensation_type), '[]'::jsonb) into v_earn from wfo.fn_wfo_current_pay_lines(p_employee_id, p_as_of) l where l.amount > 0;
  select coalesce(jsonb_agg(jsonb_build_object('config_id', c.config_id, 'code', c.code, 'label', c.component_label, 'calculation_method', c.calculation_method, 'percentage', c.percentage,
           'fixed_amount', c.fixed_amount, 'cap_amount', c.cap_amount, 'is_statutory', c.is_statutory, 'statutory_code', c.statutory_code, 'amount', case when c.calculation_method = 'fixed' then c.fixed_amount else null end,
           'source', case when c.is_statutory then 'rule' else 'config' end) order by c.display_order nulls last, c.component_label), '[]'::jsonb) into v_ded
    from wfo.wfo_payroll_component_config c
   where c.organization_id = p_organization_id and c.is_active and c.component_category = 'deduction' and coalesce(c.borne_by, 'employee') <> 'employer'
     and c.effective_from <= p_as_of and (c.effective_to is null or c.effective_to >= p_as_of) and (c.legal_entity_uuid is null or c.legal_entity_uuid = v_emp.legal_entity_uuid);
  select coalesce(jsonb_agg(jsonb_build_object('config_id', c.config_id, 'code', c.code, 'label', c.component_label, 'calculation_method', c.calculation_method, 'percentage', c.percentage,
           'fixed_amount', c.fixed_amount, 'cap_amount', c.cap_amount, 'is_statutory', c.is_statutory, 'statutory_code', c.statutory_code, 'amount', case when c.calculation_method = 'fixed' then c.fixed_amount else null end,
           'source', case when c.is_statutory then 'rule' else 'config' end) order by c.display_order nulls last, c.component_label), '[]'::jsonb) into v_er
    from wfo.wfo_payroll_component_config c
   where c.organization_id = p_organization_id and c.is_active and (c.component_category = 'employer_contribution' or (c.component_category = 'deduction' and c.borne_by = 'employer'))
     and c.effective_from <= p_as_of and (c.effective_to is null or c.effective_to >= p_as_of) and (c.legal_entity_uuid is null or c.legal_entity_uuid = v_emp.legal_entity_uuid);
  return jsonb_build_object('employee_id', p_employee_id, 'as_of', p_as_of, 'currency', v_ccy, 'earnings', v_earn, 'deductions', v_ded, 'employer_contributions', v_er, 'calc_status', 'unavailable');
end;
$fn$;
revoke all on function wfo.fn_employee_compensation_get(bigint, uuid, date) from public, anon;
grant execute on function wfo.fn_employee_compensation_get(bigint, uuid, date) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_employee_compensation_save: THE pay-writing function.
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_employee_compensation_save(p_organization_id bigint, p_employee_id uuid, p_changes jsonb, p_effective_from date, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = wfo, mfin, admin, pg_temp
as $fn$
declare
  v_emp wfo.wfo_employee; v_reason text := nullif(btrim(coalesce(p_reason, '')), ''); v_ccy text; v_line jsonb; v_type text; v_amount numeric; v_freq text; v_seen text[] := '{}';
  v_open wfo.wfo_employee_compensation; v_added integer := 0; v_closed integer := 0; v_gross numeric; v_ap record;
  v_legacy constant text[] := array['basic', 'hra', 'transport_allowance', 'other_allowance', 'wellbeing_subsidy', 'bonus'];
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
  select * into v_emp from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = p_organization_id;
  if not found then raise exception 'That record is not in your active organization.' using errcode = '42501'; end if;
  if v_emp.auth_user_id is not null and v_emp.auth_user_id = auth.uid() then
    raise exception 'You can''t change your own pay. Ask your HR admin.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_COMPENSATION'], 'CREATE')
     or not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_COMPENSATION'], 'UPDATE') then
    raise exception 'You do not have permission to change compensation.' using errcode = '42501';
  end if;
  if p_effective_from is null then raise exception 'Choose the date the new pay starts.' using errcode = '23514'; end if;
  if v_reason is null then raise exception 'Enter a reason for the change.' using errcode = '23514'; end if;
  if char_length(v_reason) > 500 then raise exception 'The reason is too long (500 characters at most).' using errcode = '23514'; end if;
  if p_changes is null or jsonb_typeof(p_changes) <> 'array' or jsonb_array_length(p_changes) = 0 then
    raise exception 'Enter at least one pay component.' using errcode = '23514';
  end if;
  -- An effective date inside a period whose payslip for this person is approved or published is refused.
  select p.period_start, p.period_end into v_ap from wfo.wfo_payslip p
   where p.employee_id = p_employee_id and p.status in ('approved', 'published') and p.period_end >= p_effective_from order by p.period_end desc limit 1;
  if found then
    raise exception 'Pay for % is already approved. Use a date after % or add an adjustment in the next run.', to_char(v_ap.period_start, 'FMMonth YYYY'), to_char(v_ap.period_end, 'FMDD Mon YYYY') using errcode = '23514';
  end if;
  select coalesce(nullif(btrim(le.functional_currency_code), ''), nullif(btrim(o.currency_code), '')) into v_ccy
    from admin.organization o left join mfin.legal_entity le on le.id = v_emp.legal_entity_uuid where o.organization_id = p_organization_id;
  if v_ccy is null then
    raise exception 'Set the organization''s currency, or give this person a legal entity, before setting pay. Nothing was saved.' using errcode = '23514';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('employee_comp:' || p_employee_id::text, 0));
  for v_line in select * from jsonb_array_elements(p_changes) loop
    if jsonb_typeof(v_line) <> 'object' or jsonb_typeof(v_line -> 'amount') is distinct from 'number' then
      raise exception 'Each pay line needs a component and a numeric amount.' using errcode = '23514';
    end if;
    v_type := lower(btrim(coalesce(v_line ->> 'compensation_type', v_line ->> 'component', '')));
    v_amount := (v_line ->> 'amount')::numeric;
    v_freq := nullif(lower(btrim(coalesce(v_line ->> 'frequency', ''))), '');
    if not (v_type = any (v_legacy) or exists (select 1 from wfo.wfo_payroll_component_config c where c.organization_id = p_organization_id and c.is_active
         and c.component_category in ('earning', 'allowance', 'variable', 'reimbursement') and (lower(c.component_type) = v_type or lower(c.code) = v_type))) then
      raise exception 'Unknown pay component "%".', v_type using errcode = '23514';
    end if;
    if v_type = any (v_seen) then raise exception 'The component "%" appears twice.', v_type using errcode = '23514'; end if;
    if v_amount < 0 or v_amount > 99999999 then raise exception 'Amounts must be between 0 and 99,999,999.' using errcode = '23514'; end if;
    if v_freq is not null and v_freq not in ('monthly', 'annual', 'hourly', 'per_period', 'one_time') then raise exception 'Unknown frequency "%".', v_freq using errcode = '23514'; end if;
    v_seen := array_append(v_seen, v_type);
    if exists (select 1 from wfo.wfo_employee_compensation c where c.employee_id = p_employee_id and c.compensation_type = v_type and c.status and c.effective_to is null and c.effective_from >= p_effective_from) then
      raise exception 'Choose a date after the current pay starts.' using errcode = '23514';
    end if;
  end loop;
  for v_line in select * from jsonb_array_elements(p_changes) loop
    v_type := lower(btrim(coalesce(v_line ->> 'compensation_type', v_line ->> 'component')));
    v_amount := (v_line ->> 'amount')::numeric;
    v_freq := nullif(lower(btrim(coalesce(v_line ->> 'frequency', ''))), '');
    select * into v_open from wfo.wfo_employee_compensation c where c.employee_id = p_employee_id and c.compensation_type = v_type and c.status and c.effective_to is null order by c.effective_from desc limit 1;
    if found and v_open.amount = v_amount then continue; end if;
    if found then
      update wfo.wfo_employee_compensation set effective_to = p_effective_from - 1, updated_at = now(), updated_by_auth_user_id = auth.uid() where employee_compensation_id = v_open.employee_compensation_id;
      v_closed := v_closed + 1;
    end if;
    if v_amount > 0 then
      insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason, status, frequency, source, legal_entity_uuid, created_by_auth_user_id, updated_by_auth_user_id)
      values (p_organization_id, p_employee_id, v_type, v_amount, v_ccy, p_effective_from, v_reason, true, coalesce(v_freq, v_open.frequency), 'manual', v_emp.legal_entity_uuid, auth.uid(), auth.uid());
      v_added := v_added + 1;
    end if;
  end loop;
  select coalesce(sum(l.amount), 0) into v_gross from wfo.fn_wfo_current_pay_lines(p_employee_id, p_effective_from) l;
  return jsonb_build_object('employee_id', p_employee_id, 'effective_from', p_effective_from, 'rows_closed', v_closed, 'rows_added', v_added, 'gross_monthly', v_gross, 'currency_code', v_ccy);
end;
$fn$;
revoke all on function wfo.fn_employee_compensation_save(bigint, uuid, jsonb, date, text) from public, anon;
grant execute on function wfo.fn_employee_compensation_save(bigint, uuid, jsonb, date, text) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_employee_compensation_history
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_employee_compensation_history(p_organization_id bigint, p_employee_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = wfo, admin, pg_temp
as $fn$
declare v_rows jsonb;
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
  if not exists (select 1 from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = p_organization_id) then
    raise exception 'That employee does not exist in this organization.' using errcode = 'P0002';
  end if;
  if not ((wfo.fn_wfo_is_own_employee(p_employee_id) and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_MY_COMP'], 'READ'))
          or admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_COMPENSATION'], 'READ')) then
    raise exception 'You do not have READ permission on Compensation.' using errcode = '42501';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object('change_id', h.change_id, 'component', h.component, 'event', h.event, 'previous_amount', h.old_amount, 'new_amount', h.new_amount, 'currency_code', h.currency_code,
           'previous_effective_from', h.old_effective_from, 'effective_from', h.new_effective_from, 'effective_to', h.new_effective_to, 'reason', h.reason, 'changed_at', h.changed_at,
           'changed_by', (select btrim(x.first_name || ' ' || x.last_name) from wfo.wfo_employee x where x.auth_user_id = h.changed_by_auth_user_id limit 1)) order by h.changed_at desc, h.change_id), '[]'::jsonb) into v_rows
    from (select * from wfo.wfo_compensation_change c where c.organization_id = p_organization_id and c.employee_id = p_employee_id order by c.changed_at desc limit 200) h;
  return jsonb_build_object('employee_id', p_employee_id, 'history', v_rows);
end;
$fn$;
revoke all on function wfo.fn_employee_compensation_history(bigint, uuid) from public, anon;
grant execute on function wfo.fn_employee_compensation_history(bigint, uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_compensation_dashboard
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_compensation_dashboard(p_organization_id bigint, p_legal_entity uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = wfo, mfin, admin, pg_temp
as $fn$
declare v_out jsonb;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_COMPENSATION'], 'READ') then
    raise exception 'You do not have READ permission on the Compensation Dashboard.' using errcode = '42501';
  end if;
  if p_legal_entity is not null and not exists (select 1 from mfin.legal_entity le where le.id = p_legal_entity and le.organization_id = p_organization_id) then
    raise exception 'That legal entity belongs to another organization.' using errcode = '23514';
  end if;
  with d as (
    select e.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name) as name, dep.department_name as department,
           exists (select 1 from wfo.fn_wfo_current_pay_lines(e.employee_id, current_date) l where l.amount > 0) as has_pay,
           exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = e.employee_id and b.status) as has_bank,
           exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = e.employee_id and t.status and t.effective_from <= current_date and (t.effective_to is null or t.effective_to >= current_date)) as has_tax,
           exists (select 1 from wfo.wfo_leave_policy lp where lp.organization_id = p_organization_id and (lp.employment_type is null or lp.employment_type = e.employment_type)
                     and lp.effective_from <= current_date and (lp.effective_to is null or lp.effective_to >= current_date)) as has_leave,
           e.legal_entity_uuid is not null as has_entity
      from wfo.wfo_employee e left join wfo.wfo_department dep on dep.department_id = e.department_id
     where e.organization_id = p_organization_id and e.employment_status = 'active' and e.worker_type is distinct from 'contractor'
       and (p_legal_entity is null or e.legal_entity_uuid = p_legal_entity)),
  need as (
    select d.*, (select jsonb_agg(m.j) from (
             select jsonb_build_object('item', 'pay', 'label', 'Pay', 'section', 'compensation') as j where not d.has_pay
             union all select jsonb_build_object('item', 'bank', 'label', 'Bank', 'section', 'bank') where not d.has_bank
             union all select jsonb_build_object('item', 'tax', 'label', 'Tax', 'section', 'tax') where not d.has_tax
             union all select jsonb_build_object('item', 'leave_policy', 'label', 'Leave policy', 'section', 'leave') where not d.has_leave
             union all select jsonb_build_object('item', 'legal_entity', 'label', 'Entity', 'section', 'entity') where not d.has_entity) m) as missing
      from d where not (d.has_pay and d.has_bank and d.has_tax and d.has_leave and d.has_entity))
  select jsonb_build_object(
    'total', (select count(*) from d),
    'configured', (select count(*) from d where has_pay),
    'incomplete', (select count(*) from need),
    'payroll_ready', (select count(*) from d where has_pay and has_bank and has_tax and has_leave),
    'pending_requests', null,
    'employees_without_legal_entity', (select count(*) from wfo.wfo_employee e where e.organization_id = p_organization_id and e.employment_status = 'active' and e.worker_type is distinct from 'contractor' and e.legal_entity_uuid is null),
    'employees_requiring_configuration', coalesce((select jsonb_agg(jsonb_build_object('employee_id', n.employee_id, 'employee_number', n.employee_number, 'name', n.name, 'department', n.department,
         'missing', n.missing, 'open_section', n.missing -> 0 ->> 'section') order by jsonb_array_length(n.missing) desc, n.employee_number) from need n), '[]'::jsonb),
    'recent_changes', coalesce((select jsonb_agg(jsonb_build_object('employee_id', r.employee_id, 'employee_number', r.employee_number, 'name', r.name, 'component', r.component, 'previous_amount', r.old_amount,
         'new_amount', r.new_amount, 'currency_code', r.currency_code, 'effective_from', r.new_effective_from, 'changed_at', r.changed_at, 'changed_by', r.changed_by) order by r.changed_at desc)
       from (select h.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name) as name, h.component, h.old_amount, h.new_amount, h.currency_code, h.new_effective_from, h.changed_at,
                    (select btrim(x.first_name || ' ' || x.last_name) from wfo.wfo_employee x where x.auth_user_id = h.changed_by_auth_user_id limit 1) as changed_by
               from wfo.wfo_compensation_change h join wfo.wfo_employee e on e.employee_id = h.employee_id
              where h.organization_id = p_organization_id and h.event <> 'baseline' and h.changed_at >= now() - interval '90 days'
                and (p_legal_entity is null or e.legal_entity_uuid = p_legal_entity) order by h.changed_at desc limit 20) r), '[]'::jsonb)) into v_out;
  return v_out;
end;
$fn$;
revoke all on function wfo.fn_compensation_dashboard(bigint, uuid) from public, anon;
grant execute on function wfo.fn_compensation_dashboard(bigint, uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- ROUTED: the old pay-writing function keeps its signature and calls the new one. (Its file-27 body is restored by the rollback.)
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create or replace function wfo.fn_wfo_set_employee_compensation(p_employee_id uuid, p_effective_from date, p_reason text, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org bigint;
begin
  select e.organization_id into v_org from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  return wfo.fn_employee_compensation_save(v_org, p_employee_id, p_lines, p_effective_from, p_reason);
end
$f$;
revoke all on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) from public, anon;
grant execute on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- ITEM 12: fn_wfo_employee_pay_status (latest row per type; the tax profile in force today).
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create or replace function wfo.fn_wfo_employee_pay_status(p_organization_id bigint)
returns table (employee_id uuid, employee_number text, display_name text, department_name text, has_pay boolean, gross_monthly numeric, currency_code text,
               has_bank boolean, bank_last4 text, has_tax boolean, tax_regime text, pan_last4 text, is_self boolean)
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_currency text;
  v_bank boolean;
  v_tax boolean;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_COMPENSATION'], 'READ') then
    raise exception 'You do not have READ permission on Compensation.' using errcode = '42501';
  end if;
  v_bank := admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_BANK'], 'READ');
  v_tax  := admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_TAX'], 'READ');
  select coalesce(nullif(btrim(o.currency_code), ''), 'USD') into v_currency from admin.organization o where o.organization_id = p_organization_id;
  v_currency := coalesce(v_currency, 'USD');

  return query
  select e.employee_id, e.employee_number, btrim(e.first_name || ' ' || e.last_name), d.department_name,
         coalesce(pay.has_pay, false), coalesce(pay.gross, 0), v_currency,
         case when v_bank then b.bank_account_id is not null else null end,
         case when v_bank then b.account_last4 else null end,
         case when v_tax then t.tax_profile_id is not null else null end,
         case when v_tax then t.tax_regime else null end,
         case when v_tax then t.pan_last4 else null end,
         (e.auth_user_id is not null and e.auth_user_id = auth.uid())
  from wfo.wfo_employee e
  left join wfo.wfo_department d on d.department_id = e.department_id
  left join lateral (select bool_or(l.amount > 0) as has_pay, sum(l.amount) as gross from wfo.fn_wfo_current_pay_lines(e.employee_id, current_date) l) pay on true
  left join wfo.wfo_employee_bank_account b on b.employee_id = e.employee_id and b.status
  left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id and t.status and t.effective_from <= current_date and (t.effective_to is null or t.effective_to >= current_date)
  where e.organization_id = p_organization_id and e.employment_status = 'active'
  order by e.employee_number;
end
$f$;
revoke all on function wfo.fn_wfo_employee_pay_status(bigint) from public, anon;
grant execute on function wfo.fn_wfo_employee_pay_status(bigint) to authenticated;

do $postcheck$
declare v_f text;
begin
  foreach v_f in array array['wfo.fn_profile_completion(bigint,uuid)', 'wfo.fn_employee_benefits_summary(bigint,uuid)', 'wfo.fn_employee_compensation_get(bigint,uuid,date)', 'wfo.fn_employee_compensation_save(bigint,uuid,jsonb,date,text)',
                              'wfo.fn_employee_compensation_history(bigint,uuid)', 'wfo.fn_compensation_dashboard(bigint,uuid)', 'wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)', 'wfo.fn_wfo_employee_pay_status(bigint)'] loop
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute') or has_function_privilege('public', to_regprocedure(v_f), 'execute')
       or not has_function_privilege('authenticated', to_regprocedure(v_f), 'execute') then
      raise exception 'C17_POSTCHECK: security definer or execute grants on % are wrong. Rolling back.', v_f;
    end if;
  end loop;
  if has_function_privilege('authenticated', 'wfo.fn_wfo_current_pay_lines(uuid,date)', 'execute') or has_function_privilege('anon', 'wfo.fn_wfo_current_pay_lines(uuid,date)', 'execute') then
    raise exception 'C17_POSTCHECK: the internal pay-lines helper is executable by a role. Rolling back.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_employee_pay_status(bigint)')) is distinct from '1bb774a0adab31b09a53fdb4ddf633d8' then
    raise exception 'C17_POSTCHECK: the stored body of fn_wfo_employee_pay_status is not the intended one. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112230000', 'profile_functions');

commit;

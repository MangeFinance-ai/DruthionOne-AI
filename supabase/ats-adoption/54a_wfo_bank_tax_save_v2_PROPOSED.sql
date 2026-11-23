-- PROPOSED -- NOT APPLIED. Payroll program, file 54a (checklist C5/C17 completion): the bank and tax save functions learn the US fields and keep tax history.
-- Records itself in supabase_migrations.schema_migrations as 20261112232000 (name wfo_bank_tax_save_v2). Apply AFTER file 54 (20261112230000) and BEFORE any screen that saves US bank or tax data. Apply together with 42 and 54 if you can.
--
-- WHY IT IS NEEDED: after file 42 the tax profile is effective-dated. The live fn_wfo_save_employee_tax_profile updates EVERY row of the employee (`where employee_id = ...`), so a second history row
-- would be overwritten. The live bank save requires an IFSC, so it cannot store a US account. Both keep their signature (uuid, jsonb) and their grants (create or replace).
-- DOES FILE 54 NEED 54a? No. 54a needs 42 and 54 only for ordering. Until 54a is applied the old functions keep working for India with a single profile row.
--
-- REPLACED (md5 guard on the stored body, taken from the live database on 11 Nov 2026):
--   wfo.fn_wfo_save_employee_tax_profile(uuid, jsonb)   md5 d447b94d7718f0e76fe47cab22507a5f  ->  891a96e79a656cb581832f5d1b11437b
--   wfo.fn_wfo_save_employee_bank_account(uuid, jsonb)  md5 24bcb27e3f5e5139dc50bfee1b841225  ->  98661aca35f626ab7ba81fb058d537fa
--
-- TAX SAVE. payload.country_code 'IN' (default) or 'US'; payload.effective_from (date, default today).
--   IN: pan, tax_regime (as before), optional pf_eligible, esi_eligible, pt_state_code, nps_opt_in (kept from the open row when absent).
--   US: filing_status single|mfj|hoh, w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income, w4_deductions, w4_extra_withholding (>= 0), state_code (generic), state_election_percent (0-100, needs a state).
--   History: a later effective_from closes the open row the day before and adds a new one; the same date and country corrects the open row in place; an earlier date, or a country change on the same date, is refused (23514).
-- BANK SAVE. payload.country_code 'IN' (default, unchanged rules) or 'US': routing_number (9 digits, ABA checksum), account_type checking|savings, account_number 4-17 digits. Encrypted like the India number; only the last four are readable.
--   Still ONE active bank row per person, updated in place (as today). No verification (CR-1).
-- Both keep: the session checks, the organization check, the own-record refusal, the advisory lock, WFO_HR_EMP_TAX / WFO_HR_EMP_BANK privileges (CREATE when none, else UPDATE). Both return the old keys plus new ones.
-- ALSO: select on the new tax-profile columns is granted to authenticated (file 42 granted only the bank ones); row access stays with the existing RLS policies.
-- Errors: 28000, 42501, 23514.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112232000') then
    raise exception 'C5A_DRIFT: ledger row 20261112232000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112230000') then
    raise exception 'C5A_DRIFT: file 54 (ledger 20261112230000) is not applied; apply it first. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)')) is distinct from 'd447b94d7718f0e76fe47cab22507a5f' then
    raise exception 'C5A_DRIFT: fn_wfo_save_employee_tax_profile is not the body this file was written against. Send the live definition. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)')) is distinct from '24bcb27e3f5e5139dc50bfee1b841225' then
    raise exception 'C5A_DRIFT: fn_wfo_save_employee_bank_account is not the body this file was written against. Send the live definition. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_tax_profile' and column_name = 'effective_from')
     or not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_bank_account' and column_name = 'routing_number_enc') then
    raise exception 'C5A_DRIFT: the file-42 columns are missing. Nothing was changed.';
  end if;
end $preflight$;

grant select (country_code, effective_from, effective_to, filing_status, w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income, w4_deductions, w4_extra_withholding,
              state_code, state_election_percent, pf_eligible, esi_eligible, pt_state_code, nps_opt_in) on wfo.wfo_employee_tax_profile to authenticated;

create or replace function wfo.fn_wfo_save_employee_tax_profile(p_employee_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org      bigint;
  v_login    uuid;
  v_any      boolean;
  v_country  text;
  v_from     date;
  v_open     wfo.wfo_employee_tax_profile;
  v_row      wfo.wfo_employee_tax_profile;
  v_pan      text;
  v_regime   text;
  v_filing   text;
  v_state    text;
  v_pct      numeric;
  v_dep      numeric;
  v_oth      numeric;
  v_ded      numeric;
  v_extra    numeric;
  v_multi    boolean;
  v_pf       boolean;
  v_esi      boolean;
  v_pt       text;
  v_nps      boolean;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if admin.fn_caller_organization_id() is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  select e.organization_id, e.auth_user_id into v_org, v_login from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if v_login is not null and v_login = auth.uid() then
    raise exception 'You cannot change your own pay details. Ask another HR admin or organization admin.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('employee_tax:' || p_employee_id::text, 0));
  select exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = p_employee_id) into v_any;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_TAX'], case when v_any then 'UPDATE' else 'CREATE' end) then
    raise exception 'You do not have % permission on Tax profile.', case when v_any then 'UPDATE' else 'CREATE' end using errcode = '42501';
  end if;

  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Tax profile details are required.' using errcode = '23514';
  end if;
  v_country := upper(btrim(coalesce(nullif(p_payload ->> 'country_code', ''), 'IN')));
  if v_country not in ('IN', 'US') then raise exception 'Tax profiles are kept for India (IN) and the United States (US).' using errcode = '23514'; end if;
  begin
    v_from := coalesce(nullif(p_payload ->> 'effective_from', '')::date, current_date);
  exception when others then
    raise exception 'Enter the start date as a valid date.' using errcode = '23514';
  end;

  select * into v_open from wfo.wfo_employee_tax_profile t where t.employee_id = p_employee_id and t.status and t.effective_to is null;

  if v_country = 'IN' then
    v_pan    := upper(regexp_replace(coalesce(p_payload ->> 'pan', ''), '[[:space:]]', '', 'g'));
    v_regime := lower(btrim(coalesce(p_payload ->> 'tax_regime', '')));
    if v_pan !~ '^[A-Z]{5}[0-9]{4}[A-Z]$' then raise exception 'Enter a valid PAN, for example ABCDE1234F.' using errcode = '23514'; end if;
    if v_regime not in ('old', 'new') then raise exception 'Choose the old or the new tax regime.' using errcode = '23514'; end if;
    -- The India extras keep the open row's value when the payload does not carry them.
    v_pf  := case when p_payload ? 'pf_eligible'  then (p_payload ->> 'pf_eligible')::boolean  else case when v_open.country_code = 'IN' then v_open.pf_eligible end end;
    v_esi := case when p_payload ? 'esi_eligible' then (p_payload ->> 'esi_eligible')::boolean else case when v_open.country_code = 'IN' then v_open.esi_eligible end end;
    v_nps := case when p_payload ? 'nps_opt_in'   then (p_payload ->> 'nps_opt_in')::boolean   else case when v_open.country_code = 'IN' then v_open.nps_opt_in end end;
    v_pt  := case when p_payload ? 'pt_state_code' then upper(nullif(btrim(p_payload ->> 'pt_state_code'), '')) else case when v_open.country_code = 'IN' then v_open.pt_state_code end end;
  else
    v_filing := lower(btrim(coalesce(p_payload ->> 'filing_status', '')));
    if v_filing not in ('single', 'mfj', 'hoh') then raise exception 'Choose a filing status: single, married filing jointly or head of household.' using errcode = '23514'; end if;
    v_state := upper(nullif(btrim(p_payload ->> 'state_code'), ''));
    if v_state is not null and v_state !~ '^[A-Z]{2}(-[A-Z0-9]{1,3})?$' then raise exception 'Enter the state as a two-letter code, for example AZ.' using errcode = '23514'; end if;
    begin
      v_pct   := nullif(p_payload ->> 'state_election_percent', '')::numeric;
      v_dep   := coalesce(nullif(p_payload ->> 'w4_dependents_amount', '')::numeric, 0);
      v_oth   := coalesce(nullif(p_payload ->> 'w4_other_income', '')::numeric, 0);
      v_ded   := coalesce(nullif(p_payload ->> 'w4_deductions', '')::numeric, 0);
      v_extra := coalesce(nullif(p_payload ->> 'w4_extra_withholding', '')::numeric, 0);
      v_multi := coalesce((p_payload ->> 'w4_step2_multiple_jobs')::boolean, false);
    exception when others then
      raise exception 'The W-4 amounts must be numbers and the multiple-jobs box must be yes or no.' using errcode = '23514';
    end;
    if least(v_dep, v_oth, v_ded, v_extra) < 0 then raise exception 'W-4 amounts cannot be negative.' using errcode = '23514'; end if;
    if v_pct is not null and (v_pct < 0 or v_pct > 100) then raise exception 'The state withholding election must be between 0 and 100 percent.' using errcode = '23514'; end if;
    if v_pct is not null and v_state is null then raise exception 'Choose the state before entering a state withholding election.' using errcode = '23514'; end if;
  end if;

  -- History is kept: a later start date closes the open row the day before and adds a new one; the same start date and country corrects it in place; an earlier start date is refused.
  if v_open.tax_profile_id is not null and v_from < v_open.effective_from then
    raise exception 'The start date is before the current profile starts on %. Choose that date or a later one.', to_char(v_open.effective_from, 'YYYY-MM-DD') using errcode = '23514';
  end if;
  if v_open.tax_profile_id is not null and v_open.country_code <> v_country and v_from = v_open.effective_from then
    raise exception 'To change the country, choose a start date after the current profile starts on %.', to_char(v_open.effective_from, 'YYYY-MM-DD') using errcode = '23514';
  end if;
  if v_open.tax_profile_id is not null and v_from > v_open.effective_from then
    update wfo.wfo_employee_tax_profile set effective_to = v_from - 1, updated_at = now(), updated_by_auth_user_id = auth.uid() where tax_profile_id = v_open.tax_profile_id;
    v_open := null;
  end if;

  if v_open.tax_profile_id is not null then
    if v_country = 'IN' then
      update wfo.wfo_employee_tax_profile set pan_enc = mfin.fn_mfin_bank_encrypt(v_pan), pan_last4 = right(v_pan, 4), tax_regime = v_regime,
             pf_eligible = v_pf, esi_eligible = v_esi, pt_state_code = v_pt, nps_opt_in = v_nps, status = true, updated_at = now(), updated_by_auth_user_id = auth.uid()
      where tax_profile_id = v_open.tax_profile_id returning * into v_row;
    else
      update wfo.wfo_employee_tax_profile set filing_status = v_filing, w4_step2_multiple_jobs = v_multi, w4_dependents_amount = v_dep, w4_other_income = v_oth,
             w4_deductions = v_ded, w4_extra_withholding = v_extra, state_code = v_state, state_election_percent = v_pct, status = true, updated_at = now(), updated_by_auth_user_id = auth.uid()
      where tax_profile_id = v_open.tax_profile_id returning * into v_row;
    end if;
  elsif v_country = 'IN' then
    insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, country_code, effective_from, pan_enc, pan_last4, tax_regime, pf_eligible, esi_eligible, pt_state_code, nps_opt_in,
                                              created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, p_employee_id, 'IN', v_from, mfin.fn_mfin_bank_encrypt(v_pan), right(v_pan, 4), v_regime, v_pf, v_esi, v_pt, v_nps, auth.uid(), auth.uid())
    returning * into v_row;
  else
    insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, country_code, effective_from, filing_status, w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income,
                                              w4_deductions, w4_extra_withholding, state_code, state_election_percent, created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, p_employee_id, 'US', v_from, v_filing, v_multi, v_dep, v_oth, v_ded, v_extra, v_state, v_pct, auth.uid(), auth.uid())
    returning * into v_row;
  end if;

  return jsonb_build_object('tax_profile_id', v_row.tax_profile_id, 'employee_id', v_row.employee_id, 'pan_last4', v_row.pan_last4, 'tax_regime', v_row.tax_regime,
    'updated_at', v_row.updated_at, 'country_code', v_row.country_code, 'effective_from', v_row.effective_from, 'filing_status', v_row.filing_status, 'state_code', v_row.state_code);
end
$f$;

create or replace function wfo.fn_wfo_save_employee_bank_account(p_employee_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org     bigint;
  v_login   uuid;
  v_exists  boolean;
  v_country text;
  v_holder  text;
  v_bank    text;
  v_branch  text;
  v_ifsc    text;
  v_number  text;
  v_confirm text;
  v_routing text;
  v_type    text;
  v_print   text;
  v_row     wfo.wfo_employee_bank_account;
  v_dup     boolean;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if admin.fn_caller_organization_id() is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  select e.organization_id, e.auth_user_id into v_org, v_login from wfo.wfo_employee e where e.employee_id = p_employee_id;
  if not found or v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if v_login is not null and v_login = auth.uid() then
    raise exception 'You cannot change your own pay details. Ask another HR admin or organization admin.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('employee_bank:' || p_employee_id::text, 0));
  select exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = p_employee_id and b.status) into v_exists;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_BANK'], case when v_exists then 'UPDATE' else 'CREATE' end) then
    raise exception 'You do not have % permission on Bank account.', case when v_exists then 'UPDATE' else 'CREATE' end using errcode = '42501';
  end if;

  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Bank account details are required.' using errcode = '23514';
  end if;
  v_country := upper(btrim(coalesce(nullif(p_payload ->> 'country_code', ''), 'IN')));
  if v_country not in ('IN', 'US') then raise exception 'Bank accounts are kept for India (IN) and the United States (US).' using errcode = '23514'; end if;
  v_holder  := nullif(btrim(p_payload ->> 'account_holder_name'), '');
  v_bank    := nullif(btrim(p_payload ->> 'bank_name'), '');
  v_branch  := nullif(btrim(p_payload ->> 'branch'), '');
  v_number  := regexp_replace(coalesce(p_payload ->> 'account_number', ''), '[[:space:]]', '', 'g');
  v_confirm := regexp_replace(coalesce(p_payload ->> 'confirm_account_number', ''), '[[:space:]]', '', 'g');
  if v_holder is null then raise exception 'Enter the account holder name.' using errcode = '23514'; end if;
  if v_bank is null then raise exception 'Enter the bank name.' using errcode = '23514'; end if;
  if v_country = 'IN' then
    v_ifsc := upper(btrim(coalesce(p_payload ->> 'ifsc', '')));
    if v_ifsc !~ '^[A-Z]{4}0[A-Z0-9]{6}$' then raise exception 'Enter a valid IFSC code, for example HDFC0001234.' using errcode = '23514'; end if;
    if v_number !~ '^[0-9]{6,18}$' then raise exception 'The account number must be 6 to 18 digits.' using errcode = '23514'; end if;
  else
    v_routing := regexp_replace(coalesce(p_payload ->> 'routing_number', ''), '[[:space:]]', '', 'g');
    v_type    := lower(btrim(coalesce(p_payload ->> 'account_type', '')));
    if v_routing !~ '^[0-9]{9}$' then raise exception 'The routing number must be 9 digits.' using errcode = '23514'; end if;
    -- ABA checksum: 3(d1+d4+d7) + 7(d2+d5+d8) + (d3+d6+d9) must be a multiple of 10.
    if (3 * (substr(v_routing, 1, 1)::int + substr(v_routing, 4, 1)::int + substr(v_routing, 7, 1)::int)
        + 7 * (substr(v_routing, 2, 1)::int + substr(v_routing, 5, 1)::int + substr(v_routing, 8, 1)::int)
        + (substr(v_routing, 3, 1)::int + substr(v_routing, 6, 1)::int + substr(v_routing, 9, 1)::int)) % 10 <> 0 then
      raise exception 'That routing number is not valid. Check the nine digits.' using errcode = '23514';
    end if;
    if v_type not in ('checking', 'savings') then raise exception 'Choose checking or savings.' using errcode = '23514'; end if;
    if v_number !~ '^[0-9]{4,17}$' then raise exception 'The account number must be 4 to 17 digits.' using errcode = '23514'; end if;
  end if;
  if v_number <> v_confirm then raise exception 'The two account numbers do not match.' using errcode = '23514'; end if;

  v_print := mfin.fn_mfin_bank_fingerprint(v_number);
  select exists (select 1 from wfo.wfo_employee_bank_account b where b.organization_id = v_org and b.status and b.employee_id <> p_employee_id and b.number_fingerprint = v_print) into v_dup;

  if v_exists then
    update wfo.wfo_employee_bank_account set account_holder_name = v_holder, bank_name = v_bank, branch = v_branch, country_code = v_country,
           ifsc = case when v_country = 'IN' then v_ifsc end,
           routing_number_enc = case when v_country = 'US' then mfin.fn_mfin_bank_encrypt(v_routing) end,
           routing_last4 = case when v_country = 'US' then right(v_routing, 4) end,
           account_type = case when v_country = 'US' then v_type end,
           account_number_enc = mfin.fn_mfin_bank_encrypt(v_number), account_last4 = right(v_number, 4), number_fingerprint = v_print,
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where employee_id = p_employee_id and status
    returning * into v_row;
  else
    insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, branch, country_code, ifsc, routing_number_enc, routing_last4, account_type,
                                               account_number_enc, account_last4, number_fingerprint, created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, p_employee_id, v_holder, v_bank, v_branch, v_country, case when v_country = 'IN' then v_ifsc end,
            case when v_country = 'US' then mfin.fn_mfin_bank_encrypt(v_routing) end, case when v_country = 'US' then right(v_routing, 4) end, case when v_country = 'US' then v_type end,
            mfin.fn_mfin_bank_encrypt(v_number), right(v_number, 4), v_print, auth.uid(), auth.uid())
    returning * into v_row;
  end if;

  return jsonb_build_object('bank_account_id', v_row.bank_account_id, 'employee_id', v_row.employee_id, 'account_holder_name', v_row.account_holder_name,
    'bank_name', v_row.bank_name, 'branch', v_row.branch, 'ifsc', v_row.ifsc, 'account_last4', v_row.account_last4, 'updated_at', v_row.updated_at,
    'duplicate_account_warning', v_dup, 'country_code', v_row.country_code, 'routing_last4', v_row.routing_last4, 'account_type', v_row.account_type);
end
$f$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)')) is distinct from '891a96e79a656cb581832f5d1b11437b'
     or (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)')) is distinct from '98661aca35f626ab7ba81fb058d537fa' then
    raise exception 'C5A_POSTCHECK: a replaced body is not the text this file installs. Rolling back.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)', 'execute') or has_function_privilege('anon', 'wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'execute') then
    raise exception 'C5A_POSTCHECK: anon can execute a save function. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112232000', 'wfo_bank_tax_save_v2');

commit;

-- ROLLBACK for file 54a (ledger 20261112232000). PROPOSED, NOT APPLIED.
-- Restores the two save functions to their live bodies (md5 d447b94d7718f0e76fe47cab22507a5f and 24bcb27e3f5e5139dc50bfee1b841225). Refuses to run, changing nothing, if either function is not the body 54a installed.
-- REFUSES also if any employee now has more than one tax-profile row or a US row, because the old tax save would overwrite history (it updates every row). Close or remove those first.
-- The column grant on the new tax-profile columns is revoked. Run it BEFORE rolling back files 54, 42 and 41.

begin;

do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112232000') then
    raise exception 'C5A_ROLLBACK_DRIFT: ledger row 20261112232000 is not there; file 54a is not applied. Nothing was changed.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)')) is distinct from '891a96e79a656cb581832f5d1b11437b'
     or (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)')) is distinct from '98661aca35f626ab7ba81fb058d537fa' then
    raise exception 'C5A_ROLLBACK_DRIFT: a save function is not the body file 54a installed. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_employee_tax_profile group by employee_id having count(*) > 1)
     or exists (select 1 from wfo.wfo_employee_tax_profile where country_code <> 'IN')
     or exists (select 1 from wfo.wfo_employee_bank_account where country_code <> 'IN') then
    raise exception 'C5A_ROLLBACK_DATA: tax history rows or US tax or bank rows exist; the old functions would overwrite or reject them. Nothing was changed.';
  end if;
end $preflight$;

revoke select (country_code, effective_from, effective_to, filing_status, w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income, w4_deductions, w4_extra_withholding,
               state_code, state_election_percent, pf_eligible, esi_eligible, pt_state_code, nps_opt_in) on wfo.wfo_employee_tax_profile from authenticated;

create or replace function wfo.fn_wfo_save_employee_tax_profile(p_employee_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org    bigint;
  v_login  uuid;
  v_exists boolean;
  v_pan    text;
  v_regime text;
  v_row    wfo.wfo_employee_tax_profile;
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
  select exists (select 1 from wfo.wfo_employee_tax_profile t where t.employee_id = p_employee_id) into v_exists;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_TAX'], case when v_exists then 'UPDATE' else 'CREATE' end) then
    raise exception 'You do not have % permission on Tax profile.', case when v_exists then 'UPDATE' else 'CREATE' end using errcode = '42501';
  end if;

  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Tax profile details are required.' using errcode = '23514';
  end if;
  v_pan    := upper(regexp_replace(coalesce(p_payload ->> 'pan', ''), '[[:space:]]', '', 'g'));
  v_regime := lower(btrim(coalesce(p_payload ->> 'tax_regime', '')));
  if v_pan !~ '^[A-Z]{5}[0-9]{4}[A-Z]$' then raise exception 'Enter a valid PAN, for example ABCDE1234F.' using errcode = '23514'; end if;
  if v_regime not in ('old', 'new') then raise exception 'Choose the old or the new tax regime.' using errcode = '23514'; end if;

  if v_exists then
    update wfo.wfo_employee_tax_profile set pan_enc = mfin.fn_mfin_bank_encrypt(v_pan), pan_last4 = right(v_pan, 4), tax_regime = v_regime, status = true,
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where employee_id = p_employee_id
    returning * into v_row;
  else
    insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, pan_enc, pan_last4, tax_regime, created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, p_employee_id, mfin.fn_mfin_bank_encrypt(v_pan), right(v_pan, 4), v_regime, auth.uid(), auth.uid())
    returning * into v_row;
  end if;

  return jsonb_build_object('tax_profile_id', v_row.tax_profile_id, 'employee_id', v_row.employee_id, 'pan_last4', v_row.pan_last4, 'tax_regime', v_row.tax_regime,
    'updated_at', v_row.updated_at);
end
$f$;

create or replace function wfo.fn_wfo_save_employee_bank_account(p_employee_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org     bigint;
  v_login   uuid;
  v_exists  boolean;
  v_holder  text;
  v_bank    text;
  v_branch  text;
  v_ifsc    text;
  v_number  text;
  v_confirm text;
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
  v_holder  := nullif(btrim(p_payload ->> 'account_holder_name'), '');
  v_bank    := nullif(btrim(p_payload ->> 'bank_name'), '');
  v_branch  := nullif(btrim(p_payload ->> 'branch'), '');
  v_ifsc    := upper(btrim(coalesce(p_payload ->> 'ifsc', '')));
  v_number  := regexp_replace(coalesce(p_payload ->> 'account_number', ''), '[[:space:]]', '', 'g');
  v_confirm := regexp_replace(coalesce(p_payload ->> 'confirm_account_number', ''), '[[:space:]]', '', 'g');
  if v_holder is null then raise exception 'Enter the account holder name.' using errcode = '23514'; end if;
  if v_bank is null then raise exception 'Enter the bank name.' using errcode = '23514'; end if;
  if v_ifsc !~ '^[A-Z]{4}0[A-Z0-9]{6}$' then raise exception 'Enter a valid IFSC code, for example HDFC0001234.' using errcode = '23514'; end if;
  if v_number !~ '^[0-9]{6,18}$' then raise exception 'The account number must be 6 to 18 digits.' using errcode = '23514'; end if;
  if v_number <> v_confirm then raise exception 'The two account numbers do not match.' using errcode = '23514'; end if;

  v_print := mfin.fn_mfin_bank_fingerprint(v_number);
  select exists (select 1 from wfo.wfo_employee_bank_account b where b.organization_id = v_org and b.status and b.employee_id <> p_employee_id and b.number_fingerprint = v_print) into v_dup;

  if v_exists then
    update wfo.wfo_employee_bank_account set account_holder_name = v_holder, bank_name = v_bank, branch = v_branch, ifsc = v_ifsc,
           account_number_enc = mfin.fn_mfin_bank_encrypt(v_number), account_last4 = right(v_number, 4), number_fingerprint = v_print,
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where employee_id = p_employee_id and status
    returning * into v_row;
  else
    insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, branch, ifsc, account_number_enc, account_last4, number_fingerprint,
                                               created_by_auth_user_id, updated_by_auth_user_id)
    values (v_org, p_employee_id, v_holder, v_bank, v_branch, v_ifsc, mfin.fn_mfin_bank_encrypt(v_number), right(v_number, 4), v_print, auth.uid(), auth.uid())
    returning * into v_row;
  end if;

  return jsonb_build_object('bank_account_id', v_row.bank_account_id, 'employee_id', v_row.employee_id, 'account_holder_name', v_row.account_holder_name,
    'bank_name', v_row.bank_name, 'branch', v_row.branch, 'ifsc', v_row.ifsc, 'account_last4', v_row.account_last4, 'updated_at', v_row.updated_at,
    'duplicate_account_warning', v_dup);
end
$f$;

do $postcheck$
begin
  if (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)')) is distinct from 'd447b94d7718f0e76fe47cab22507a5f'
     or (select md5(prosrc) from pg_proc where oid = to_regprocedure('wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)')) is distinct from '24bcb27e3f5e5139dc50bfee1b841225' then
    raise exception 'C5A_ROLLBACK_POSTCHECK: a restored body does not match. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

delete from supabase_migrations.schema_migrations where version = '20261112232000';

commit;

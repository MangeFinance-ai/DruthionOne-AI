-- PROPOSED -- NOT APPLIED. Employee self-service, file 82: a person ADDS their own bank account (once). Records itself in supabase_migrations.schema_migrations as 20261112294000 (name wfo_my_bank_self_service).
-- Apply AFTER the app that calls it is deployed, and AFTER file 56 (the WFO_MY_BANK interface row). Then review 82g_wfo_my_bank_grants_REVIEW.sql and press Role Permissions Save for Employee.
--
-- OWNER'S DECISION (12 Nov 2026): employees add, change and remove their OWN bank account, with no HR approval (it is their personal detail). Leave, compensation, tax profile and benefits stay read only for them.
--
-- WHY NEW FUNCTIONS AND NOT THE EXISTING SAVE: wfo.fn_wfo_save_employee_bank_account refuses anyone's OWN record unless they are an organization admin (file 69), and requires the HR privilege WFO_HR_EMP_BANK.
-- Loosening that would let any HR user change their own pay details. These two functions are separate and narrow:
--   wfo.fn_wfo_save_my_bank_account(jsonb)  adds the caller's bank account, or replaces it in place (one active account per person, as today). CREATE on WFO_MY_BANK when none is on file, UPDATE when one is.
--   wfo.fn_wfo_remove_my_bank_account()     deactivates the caller's active account (status false; the row is kept for audit, the account number stays encrypted). DELETE on WFO_MY_BANK.
--   * both work on the CALLER'S OWN employee record only (wfo.fn_current_employee_id()); there is no employee argument, so neither can be pointed at someone else;
--   * the same validation, encryption and duplicate-number warning as the HR save (IFSC for India; ABA-checked routing for the US); only the last four digits are ever readable;
--   * every change stamps updated_by_auth_user_id and updated_at.
-- Errors: 28000 (no session / password change pending), 42501 (not allowed), 23514 (bad input / nothing to remove), P0002 (no employee record).

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112294000') then
    raise exception 'MY_BANK_DRIFT: ledger row 20261112294000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_MY_BANK' and status = true) then
    raise exception 'MY_BANK_DRIFT: interface WFO_MY_BANK is missing (apply file 56 first). Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_current_employee_id()') is null or to_regprocedure('mfin.fn_mfin_bank_encrypt(text)') is null or to_regprocedure('mfin.fn_mfin_bank_fingerprint(text)') is null then
    raise exception 'MY_BANK_DRIFT: a helper this function calls (fn_current_employee_id, fn_mfin_bank_encrypt, fn_mfin_bank_fingerprint) is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_bank_account' and column_name = 'routing_number_enc') then
    raise exception 'MY_BANK_DRIFT: the US bank columns are missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_wfo_save_my_bank_account(jsonb)') is not null or to_regprocedure('wfo.fn_wfo_remove_my_bank_account()') is not null then
    raise exception 'MY_BANK_DRIFT: wfo.fn_wfo_save_my_bank_account or fn_wfo_remove_my_bank_account already exists. Nothing was changed.';
  end if;
end $preflight$;

create function wfo.fn_wfo_save_my_bank_account(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = wfo, pg_temp
as $f$
declare
  v_org     bigint;
  v_emp     uuid;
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
  v_exists  boolean;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  v_emp := wfo.fn_current_employee_id();
  if v_emp is null then
    raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('employee_bank:' || v_emp::text, 0));
  select exists (select 1 from wfo.wfo_employee_bank_account b where b.employee_id = v_emp and b.status) into v_exists;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_BANK'], case when v_exists then 'UPDATE' else 'CREATE' end) then
    raise exception 'You do not have % permission on your bank account.', case when v_exists then 'UPDATE' else 'CREATE' end using errcode = '42501';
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
  select exists (select 1 from wfo.wfo_employee_bank_account b where b.organization_id = v_org and b.status and b.employee_id <> v_emp and b.number_fingerprint = v_print) into v_dup;

  if v_exists then
    update wfo.wfo_employee_bank_account set account_holder_name = v_holder, bank_name = v_bank, branch = v_branch, country_code = v_country,
           ifsc = case when v_country = 'IN' then v_ifsc end,
           routing_number_enc = case when v_country = 'US' then mfin.fn_mfin_bank_encrypt(v_routing) end,
           routing_last4 = case when v_country = 'US' then right(v_routing, 4) end,
           account_type = case when v_country = 'US' then v_type end,
           account_number_enc = mfin.fn_mfin_bank_encrypt(v_number), account_last4 = right(v_number, 4), number_fingerprint = v_print,
           updated_at = now(), updated_by_auth_user_id = auth.uid()
    where employee_id = v_emp and status
    returning * into v_row;
  else
  insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, branch, country_code, ifsc, routing_number_enc, routing_last4, account_type,
                                             account_number_enc, account_last4, number_fingerprint, created_by_auth_user_id, updated_by_auth_user_id)
  values (v_org, v_emp, v_holder, v_bank, v_branch, v_country, case when v_country = 'IN' then v_ifsc end,
          case when v_country = 'US' then mfin.fn_mfin_bank_encrypt(v_routing) end, case when v_country = 'US' then right(v_routing, 4) end, case when v_country = 'US' then v_type end,
          mfin.fn_mfin_bank_encrypt(v_number), right(v_number, 4), v_print, auth.uid(), auth.uid())
  returning * into v_row;
  end if;

  return jsonb_build_object('bank_account_id', v_row.bank_account_id, 'account_last4', v_row.account_last4, 'country_code', v_row.country_code, 'duplicate_account_warning', v_dup);
end
$f$;

create function wfo.fn_wfo_remove_my_bank_account()
returns jsonb
language plpgsql
security definer
set search_path = wfo, pg_temp
as $f$
declare
  v_org bigint;
  v_emp uuid;
  v_n   integer;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  v_emp := wfo.fn_current_employee_id();
  if v_emp is null then
    raise exception 'No employee record for the signed-in user in the active organization.' using errcode = 'P0002';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_BANK'], 'DELETE') then
    raise exception 'You do not have permission to remove your bank account.' using errcode = '42501';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('employee_bank:' || v_emp::text, 0));
  update wfo.wfo_employee_bank_account set status = false, updated_at = now(), updated_by_auth_user_id = auth.uid()
   where employee_id = v_emp and organization_id = v_org and status;
  get diagnostics v_n = row_count;
  if v_n = 0 then raise exception 'There is no bank account on file to remove.' using errcode = '23514'; end if;
  return jsonb_build_object('removed', v_n);
end
$f$;

revoke all on function wfo.fn_wfo_remove_my_bank_account() from public, anon;
grant execute on function wfo.fn_wfo_remove_my_bank_account() to authenticated, service_role;
revoke all on function wfo.fn_wfo_save_my_bank_account(jsonb) from public, anon;
grant execute on function wfo.fn_wfo_save_my_bank_account(jsonb) to authenticated, service_role;

do $postcheck$
begin
  if to_regprocedure('wfo.fn_wfo_save_my_bank_account(jsonb)') is null then
    raise exception 'MY_BANK_POSTCHECK: the function was not created. Rolling back.';
  end if;
  if to_regprocedure('wfo.fn_wfo_remove_my_bank_account()') is null then
    raise exception 'MY_BANK_POSTCHECK: the remove function was not created. Rolling back.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_wfo_save_my_bank_account(jsonb)', 'execute') or has_function_privilege('anon', 'wfo.fn_wfo_remove_my_bank_account()', 'execute') then
    raise exception 'MY_BANK_POSTCHECK: anon can execute the function. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112294000', 'wfo_my_bank_self_service');

commit;

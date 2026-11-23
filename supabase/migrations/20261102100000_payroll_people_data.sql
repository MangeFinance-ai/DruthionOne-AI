-- PROPOSED -- NOT APPLIED. Payroll build, file 27: pay, bank account and tax data for People > Compensation (the database half).
-- Records itself in supabase_migrations.schema_migrations as 20261102100000 (name payroll_people_data). Needs files 12 and 13 (and 24 and 26 for the admin screens that sit on top of it, in a later file).
-- Apply BEFORE file 28 (the cascade file). Nothing here is applied by the build session; the owner pastes it in the SQL Editor.
--
-- WHAT IT CREATES
--   Tables      wfo.wfo_employee_bank_account, wfo.wfo_employee_tax_profile (ciphertext only; one active bank row per employee, one tax row per employee)
--   Functions   wfo.fn_wfo_is_own_employee(uuid)                                  helper used by the policies below (yes/no, nothing else)
--               wfo.fn_wfo_save_employee_bank_account(uuid, jsonb)  -> jsonb      the ONLY write path for bank accounts, returns the masked row
--               wfo.fn_wfo_save_employee_tax_profile(uuid, jsonb)   -> jsonb      the ONLY write path for tax profiles, returns the masked row
--               wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) -> jsonb   ONE atomic, effective-dated pay change (the future request portal calls it unchanged: keep the signature)
--               wfo.fn_wfo_employee_pay_status(bigint) -> table                   one row per active employee for the Compensation list and tiles
--   Policies    REPLACED: wfo_employee_compensation_insert and wfo_employee_compensation_update (same names, same privilege checks, plus "the row's employee is not the caller")
--               CREATED on both new tables: select / insert / update (permissive, privilege-keyed, insert and update also "not the caller") and the two standard RESTRICTIVE ones
--               (active_organization_only, must_change_password_guard) copied from the live wfo_employee_compensation shapes.
--
-- !! REVIEW THIS PROMINENTLY: the replaced policies change who can write wfo_employee_compensation through the table API.
--    OWNER RULE (2 Nov 2026): nobody changes their OWN compensation, bank account or tax profile, including HR admins and organization admins.
--    The three write functions refuse it (42501 "You cannot change your own pay details. Ask another HR admin or organization admin.") and the table path is closed the same way.
--    Reading your own record is unchanged. Consequence: anyone who may edit pay (organization admin, WFO admin, HR admin) can set another person's pay but never their own.
--    With one admin account, that account's own pay is set by a different person holding HR admin, WFO admin or organization admin, by a database operator, or later by a custom role.
--    Where the login link (wfo_employee.auth_user_id) is NULL nothing is blocked, because there is no login to compare.
--
-- ENCRYPTION: no Vault secrets are created. The company bank-account pattern is reused: mfin.fn_mfin_bank_encrypt(text) returns bytea, mfin.fn_mfin_bank_fingerprint(text) is an HMAC.
--    Both are SECURITY DEFINER and not executable by authenticated; the functions below run as the owner and call them. The full number never leaves the function: it is not
--    returned, not logged, not put in an error message. authenticated and anon cannot SELECT account_number_enc, number_fingerprint or pan_enc and cannot INSERT, UPDATE or DELETE
--    on either table at all. The bank sheet (a later file) is the only intended reader of the ciphertext.
--
-- WHY amount 0 ONLY CLOSES: the payroll generator reads rows effective in the month and skips an amount of 0, so 0 means "no such pay". Writing a 0 row would make a person whose
--    every component was set to 0 still get an empty payslip; closing the open row leaves the person skipped, which is what "no pay" means. The closed row keeps its dates as history.
--    A line whose amount equals the open row's amount is skipped (nothing to change); a line for a component the person never had, with amount 0, does nothing.
--
-- NOT VERIFIED (no live read): the live bodies of mfin.fn_mfin_bank_encrypt / fn_mfin_bank_fingerprint (this file checks they exist and takes text -> bytea / text), whether other
--    triggers exist on wfo.wfo_employee_compensation (the whole file is one transaction and a failure rolls everything back), and the live grants for default privileges on new wfo tables
--    (this file revokes everything and grants back only the safe columns, so the result does not depend on them).

begin;

do $preflight$
declare
  v_missing text[] := '{}';
  v_col text;
  v_def text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102100000') then
    raise exception 'PEOPLE_DATA_DRIFT: ledger row 20261102100000 already exists; this file is already applied.';
  end if;
  if to_regclass('wfo.wfo_employee_bank_account') is not null or to_regclass('wfo.wfo_employee_tax_profile') is not null then
    raise exception 'PEOPLE_DATA_DRIFT: wfo.wfo_employee_bank_account or wfo.wfo_employee_tax_profile already exists. Nothing was changed.';
  end if;
  if to_regclass('wfo.wfo_employee') is null then v_missing := array_append(v_missing, 'wfo.wfo_employee'); end if;
  if to_regclass('wfo.wfo_employee_compensation') is null then v_missing := array_append(v_missing, 'wfo.wfo_employee_compensation'); end if;
  if to_regclass('wfo.wfo_department') is null then v_missing := array_append(v_missing, 'wfo.wfo_department'); end if;
  if to_regclass('admin.organization') is null then v_missing := array_append(v_missing, 'admin.organization'); end if;
  if to_regclass('supabase_migrations.schema_migrations') is null then v_missing := array_append(v_missing, 'supabase_migrations.schema_migrations'); end if;
  if cardinality(v_missing) > 0 then
    raise exception 'PEOPLE_DATA_DRIFT: missing objects: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;

  v_missing := '{}';
  foreach v_col in array array['employee_id','organization_id','compensation_type','amount','currency_code','effective_from','effective_to','change_reason','status','created_at','updated_at','created_by_auth_user_id','updated_by_auth_user_id'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_compensation' and column_name = v_col) then v_missing := array_append(v_missing, 'wfo_employee_compensation.' || v_col); end if;
  end loop;
  foreach v_col in array array['employee_id','organization_id','auth_user_id','employee_number','first_name','last_name','department_id','employment_status'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = v_col) then v_missing := array_append(v_missing, 'wfo_employee.' || v_col); end if;
  end loop;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_department' and column_name = 'department_name') then v_missing := array_append(v_missing, 'wfo_department.department_name'); end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'currency_code') then v_missing := array_append(v_missing, 'organization.currency_code'); end if;
  if cardinality(v_missing) > 0 then
    raise exception 'PEOPLE_DATA_DRIFT: missing columns: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;

  -- The helpers this file calls.
  if to_regprocedure('mfin.fn_mfin_bank_encrypt(text)') is null or to_regprocedure('mfin.fn_mfin_bank_fingerprint(text)') is null then
    raise exception 'PEOPLE_DATA_DRIFT: mfin.fn_mfin_bank_encrypt(text) or mfin.fn_mfin_bank_fingerprint(text) is missing. Nothing was changed.';
  end if;
  if (select prorettype from pg_proc where oid = to_regprocedure('mfin.fn_mfin_bank_encrypt(text)')) <> 'bytea'::regtype then
    raise exception 'PEOPLE_DATA_DRIFT: mfin.fn_mfin_bank_encrypt(text) no longer returns bytea. Nothing was changed.';
  end if;
  if (select prorettype from pg_proc where oid = to_regprocedure('mfin.fn_mfin_bank_fingerprint(text)')) <> 'text'::regtype then
    raise exception 'PEOPLE_DATA_DRIFT: mfin.fn_mfin_bank_fingerprint(text) no longer returns text. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PEOPLE_DATA_DRIFT: an admin helper (caller organization, password guard, privilege check, active-user check) is missing. Nothing was changed.';
  end if;

  -- The policies this file replaces and copies must be the ones the rollback restores.
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_compensation'::regclass) then
    raise exception 'PEOPLE_DATA_DRIFT: row level security is off on wfo.wfo_employee_compensation. Nothing was changed.';
  end if;
  select with_check into v_def from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation' and policyname = 'wfo_employee_compensation_insert';
  if v_def is null or v_def <> 'admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[''WFO_HR_EMP_COMPENSATION''::text], ''CREATE''::text)' then
    raise exception 'PEOPLE_DATA_DRIFT: policy wfo_employee_compensation_insert is not the definition the rollback restores (found %). Nothing was changed.', coalesce(v_def, 'no policy');
  end if;
  select qual || ' || ' || with_check into v_def from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation' and policyname = 'wfo_employee_compensation_update';
  if v_def is null or v_def <> 'admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[''WFO_HR_EMP_COMPENSATION''::text], ''UPDATE''::text) || admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[''WFO_HR_EMP_COMPENSATION''::text], ''UPDATE''::text)' then
    raise exception 'PEOPLE_DATA_DRIFT: policy wfo_employee_compensation_update is not the definition the rollback restores (found %). Nothing was changed.', coalesce(v_def, 'no policy');
  end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation'
        and policyname in ('active_organization_only','must_change_password_guard') and permissive = 'RESTRICTIVE') <> 2 then
    raise exception 'PEOPLE_DATA_DRIFT: the two standard restrictive policies (active_organization_only, must_change_password_guard) are not both on wfo.wfo_employee_compensation. Nothing was changed.';
  end if;
end $preflight$;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- Helper for the policies: is this employee the signed-in user? Yes/no only. SECURITY DEFINER so a caller without READ on wfo_employee cannot dodge the check.
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_is_own_employee(p_employee_id uuid) returns boolean
language sql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
  select exists (select 1 from wfo.wfo_employee e where e.employee_id = p_employee_id and e.auth_user_id is not null and e.auth_user_id = auth.uid())
$f$;
revoke all on function wfo.fn_wfo_is_own_employee(uuid) from public, anon;
grant execute on function wfo.fn_wfo_is_own_employee(uuid) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- Tables
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create table wfo.wfo_employee_bank_account (
  bank_account_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_id uuid not null references wfo.wfo_employee (employee_id),
  account_holder_name text not null,
  bank_name text not null,
  branch text,
  ifsc text not null,
  account_number_enc bytea not null,
  account_last4 text not null,
  number_fingerprint text,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  constraint wfo_employee_bank_account_ifsc_check check (ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'),
  constraint wfo_employee_bank_account_last4_check check (char_length(account_last4) = 4)
);
create unique index ux_wfo_employee_bank_account_active on wfo.wfo_employee_bank_account (employee_id) where status;
create index ix_wfo_employee_bank_account_org on wfo.wfo_employee_bank_account (organization_id);
create index ix_wfo_employee_bank_account_fingerprint on wfo.wfo_employee_bank_account (organization_id, number_fingerprint) where status;

create table wfo.wfo_employee_tax_profile (
  tax_profile_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_id uuid not null unique references wfo.wfo_employee (employee_id),
  pan_enc bytea,
  pan_last4 text,
  tax_regime text,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  constraint wfo_employee_tax_profile_regime_check check (tax_regime in ('old', 'new')),
  constraint wfo_employee_tax_profile_last4_check check (pan_last4 is null or char_length(pan_last4) = 4)
);
create index ix_wfo_employee_tax_profile_org on wfo.wfo_employee_tax_profile (organization_id);

alter table wfo.wfo_employee_bank_account enable row level security;
alter table wfo.wfo_employee_tax_profile enable row level security;

-- Column privileges: nothing by default, then SELECT on the safe columns only. No INSERT, UPDATE or DELETE for anyone but the functions (owner).
revoke all on table wfo.wfo_employee_bank_account from public, anon, authenticated;
revoke all on table wfo.wfo_employee_tax_profile from public, anon, authenticated;
grant select (bank_account_id, organization_id, employee_id, account_holder_name, bank_name, branch, ifsc, account_last4, status, created_at, updated_at, created_by_auth_user_id, updated_by_auth_user_id)
  on wfo.wfo_employee_bank_account to authenticated;
grant select (tax_profile_id, organization_id, employee_id, pan_last4, tax_regime, status, created_at, updated_at, created_by_auth_user_id, updated_by_auth_user_id)
  on wfo.wfo_employee_tax_profile to authenticated;

-- Policies on the new tables: the shape of wfo_employee_compensation (select READ, insert CREATE, update UPDATE, NO delete policy), plus the two standard restrictive ones, plus "not yourself".
create policy active_organization_only on wfo.wfo_employee_bank_account as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_employee_bank_account as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_employee_bank_account_select on wfo.wfo_employee_bank_account for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_BANK']::text[], 'READ'));
create policy wfo_employee_bank_account_insert on wfo.wfo_employee_bank_account for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_BANK']::text[], 'CREATE') and not wfo.fn_wfo_is_own_employee(employee_id));
create policy wfo_employee_bank_account_update on wfo.wfo_employee_bank_account for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_BANK']::text[], 'UPDATE') and not wfo.fn_wfo_is_own_employee(employee_id))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_BANK']::text[], 'UPDATE') and not wfo.fn_wfo_is_own_employee(employee_id));

create policy active_organization_only on wfo.wfo_employee_tax_profile as restrictive for all to authenticated
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_employee_tax_profile as restrictive for all to authenticated
  using (((select admin.fn_session_must_change_password()) is not true)) with check (((select admin.fn_session_must_change_password()) is not true));
create policy wfo_employee_tax_profile_select on wfo.wfo_employee_tax_profile for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_TAX']::text[], 'READ'));
create policy wfo_employee_tax_profile_insert on wfo.wfo_employee_tax_profile for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_TAX']::text[], 'CREATE') and not wfo.fn_wfo_is_own_employee(employee_id));
create policy wfo_employee_tax_profile_update on wfo.wfo_employee_tax_profile for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_TAX']::text[], 'UPDATE') and not wfo.fn_wfo_is_own_employee(employee_id))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_TAX']::text[], 'UPDATE') and not wfo.fn_wfo_is_own_employee(employee_id));

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- REPLACED POLICIES on wfo.wfo_employee_compensation (insert and update only; select and delete are untouched). The rollback restores the exact live definitions.
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
drop policy wfo_employee_compensation_insert on wfo.wfo_employee_compensation;
create policy wfo_employee_compensation_insert on wfo.wfo_employee_compensation for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE') and not wfo.fn_wfo_is_own_employee(employee_id));
drop policy wfo_employee_compensation_update on wfo.wfo_employee_compensation;
create policy wfo_employee_compensation_update on wfo.wfo_employee_compensation for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'UPDATE') and not wfo.fn_wfo_is_own_employee(employee_id))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'UPDATE') and not wfo.fn_wfo_is_own_employee(employee_id));

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_wfo_save_employee_bank_account
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_save_employee_bank_account(p_employee_id uuid, p_payload jsonb) returns jsonb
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
revoke all on function wfo.fn_wfo_save_employee_bank_account(uuid, jsonb) from public, anon;
grant execute on function wfo.fn_wfo_save_employee_bank_account(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_wfo_save_employee_tax_profile
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_save_employee_tax_profile(p_employee_id uuid, p_payload jsonb) returns jsonb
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
revoke all on function wfo.fn_wfo_save_employee_tax_profile(uuid, jsonb) from public, anon;
grant execute on function wfo.fn_wfo_save_employee_tax_profile(uuid, jsonb) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_wfo_set_employee_compensation: ONE atomic effective-dated change. the future request portal calls this unchanged, so the signature is stable.
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_set_employee_compensation(p_employee_id uuid, p_effective_from date, p_reason text, p_lines jsonb) returns jsonb
language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_org      bigint;
  v_login    uuid;
  v_reason   text := nullif(btrim(coalesce(p_reason, '')), '');
  v_currency text;
  v_line     jsonb;
  v_type     text;
  v_amount   numeric;
  v_seen     text[] := '{}';
  v_open     wfo.wfo_employee_compensation;
  v_added    integer := 0;
  v_closed   integer := 0;
  v_gross    numeric;
  v_allowed  constant text[] := array['basic', 'hra', 'transport_allowance', 'other_allowance', 'wellbeing_subsidy', 'bonus'];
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
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION'], 'CREATE')
     or not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION'], 'UPDATE') then
    raise exception 'You do not have permission to change compensation.' using errcode = '42501';
  end if;

  if p_effective_from is null then raise exception 'Choose the date the new pay starts.' using errcode = '23514'; end if;
  if v_reason is null then raise exception 'Enter a reason for the change.' using errcode = '23514'; end if;
  if char_length(v_reason) > 500 then raise exception 'The reason is too long (500 characters at most).' using errcode = '23514'; end if;
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'Enter at least one pay component.' using errcode = '23514';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('employee_comp:' || p_employee_id::text, 0));
  select coalesce(nullif(btrim(o.currency_code), ''), 'USD') into v_currency from admin.organization o where o.organization_id = v_org;
  v_currency := coalesce(v_currency, 'USD');

  -- Validate every line before writing anything (the function is one transaction anyway; this gives a clean message first).
  for v_line in select * from jsonb_array_elements(p_lines) loop
    if jsonb_typeof(v_line) <> 'object' or jsonb_typeof(v_line -> 'amount') is distinct from 'number' then
      raise exception 'Each pay line needs a component and a numeric amount.' using errcode = '23514';
    end if;
    v_type := lower(btrim(coalesce(v_line ->> 'compensation_type', '')));
    v_amount := (v_line ->> 'amount')::numeric;
    if not (v_type = any (v_allowed)) then raise exception 'Unknown pay component "%".', v_type using errcode = '23514'; end if;
    if v_type = any (v_seen) then raise exception 'The component "%" appears twice.', v_type using errcode = '23514'; end if;
    if v_amount < 0 or v_amount > 99999999 then raise exception 'Amounts must be between 0 and 99,999,999.' using errcode = '23514'; end if;
    v_seen := array_append(v_seen, v_type);
    if exists (select 1 from wfo.wfo_employee_compensation c
               where c.employee_id = p_employee_id and c.compensation_type = v_type and c.status and c.effective_to is null and c.effective_from >= p_effective_from) then
      raise exception 'Choose a date after the current pay starts.' using errcode = '23514';
    end if;
  end loop;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_type := lower(btrim(v_line ->> 'compensation_type'));
    v_amount := (v_line ->> 'amount')::numeric;
    select * into v_open from wfo.wfo_employee_compensation c
    where c.employee_id = p_employee_id and c.compensation_type = v_type and c.status and c.effective_to is null
    order by c.effective_from desc limit 1;
    if found and v_open.amount = v_amount then continue; end if;   -- nothing to change
    if found then
      update wfo.wfo_employee_compensation set effective_to = p_effective_from - 1, updated_at = now(), updated_by_auth_user_id = auth.uid()
      where employee_compensation_id = v_open.employee_compensation_id;
      v_closed := v_closed + 1;
    end if;
    if v_amount > 0 then
      insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason, status,
                                                 created_by_auth_user_id, updated_by_auth_user_id)
      values (v_org, p_employee_id, v_type, v_amount, v_currency, p_effective_from, v_reason, true, auth.uid(), auth.uid());
      v_added := v_added + 1;
    end if;
  end loop;

  select coalesce(sum(c.amount), 0) into v_gross from wfo.wfo_employee_compensation c
  where c.employee_id = p_employee_id and c.status and c.effective_from <= p_effective_from and (c.effective_to is null or c.effective_to >= p_effective_from);

  return jsonb_build_object('employee_id', p_employee_id, 'effective_from', p_effective_from, 'rows_closed', v_closed, 'rows_added', v_added,
    'gross_monthly', v_gross, 'currency_code', v_currency);
end
$f$;
revoke all on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) from public, anon;
grant execute on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
-- fn_wfo_employee_pay_status: the list and tiles of People > Compensation.
-- NULL IS NOT FALSE: has_bank, bank_last4, has_tax, tax_regime and pan_last4 come back NULL when the caller cannot READ that screen (WFO_HR_EMP_BANK / WFO_HR_EMP_TAX).
-- A screen must render NULL as "No access" and never as "Not on file"; false means "we looked, and there is none". is_self is true for the caller's own record.
-- ---------------------------------------------------------------------------------------------------------------------------------------------------
create function wfo.fn_wfo_employee_pay_status(p_organization_id bigint)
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
  left join lateral (select bool_or(c.amount > 0) as has_pay, sum(c.amount) as gross
                     from wfo.wfo_employee_compensation c
                     where c.employee_id = e.employee_id and c.status and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date)) pay on true
  left join wfo.wfo_employee_bank_account b on b.employee_id = e.employee_id and b.status
  left join wfo.wfo_employee_tax_profile t on t.employee_id = e.employee_id and t.status
  where e.organization_id = p_organization_id and e.employment_status = 'active'
  order by e.employee_number;
end
$f$;
revoke all on function wfo.fn_wfo_employee_pay_status(bigint) from public, anon;
grant execute on function wfo.fn_wfo_employee_pay_status(bigint) to authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------------------------
do $postcheck$
declare v_def text;
begin
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_bank_account'::regclass) or not (select relrowsecurity from pg_class where oid = 'wfo.wfo_employee_tax_profile'::regclass) then
    raise exception 'PEOPLE_DATA_POSTCHECK: row level security is not on for a new table. Rolling back.';
  end if;
  if has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'account_number_enc', 'select')
     or has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'number_fingerprint', 'select')
     or has_column_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'pan_enc', 'select')
     or has_column_privilege('anon', 'wfo.wfo_employee_bank_account', 'account_number_enc', 'select')
     or has_column_privilege('anon', 'wfo.wfo_employee_tax_profile', 'pan_enc', 'select') then
    raise exception 'PEOPLE_DATA_POSTCHECK: a ciphertext column is readable by authenticated or anon. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'insert') or has_table_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'update')
     or has_table_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'delete') or has_table_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'insert')
     or has_table_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'update') or has_table_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'delete')
     or has_any_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'insert,update') or has_any_column_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'insert,update') then
    raise exception 'PEOPLE_DATA_POSTCHECK: authenticated can write a new table directly. Rolling back.';
  end if;
  foreach v_def in array array['wfo.fn_wfo_is_own_employee(uuid)', 'wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)',
                               'wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)', 'wfo.fn_wfo_employee_pay_status(bigint)'] loop
    if to_regprocedure(v_def) is null then raise exception 'PEOPLE_DATA_POSTCHECK: % was not created. Rolling back.', v_def; end if;
    if has_function_privilege('anon', to_regprocedure(v_def), 'execute') or has_function_privilege('public', to_regprocedure(v_def), 'execute') or not has_function_privilege('authenticated', to_regprocedure(v_def), 'execute') then
      raise exception 'PEOPLE_DATA_POSTCHECK: execute grants on % are wrong. Rolling back.', v_def;
    end if;
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_def)) then raise exception 'PEOPLE_DATA_POSTCHECK: % is not SECURITY DEFINER. Rolling back.', v_def; end if;
  end loop;
  select with_check into v_def from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation' and policyname = 'wfo_employee_compensation_insert';
  if v_def is null or position('fn_wfo_is_own_employee' in v_def) = 0 then raise exception 'PEOPLE_DATA_POSTCHECK: the compensation insert policy was not replaced. Rolling back.'; end if;
  select with_check into v_def from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_compensation' and policyname = 'wfo_employee_compensation_update';
  if v_def is null or position('fn_wfo_is_own_employee' in v_def) = 0 then raise exception 'PEOPLE_DATA_POSTCHECK: the compensation update policy was not replaced. Rolling back.'; end if;
  if (select count(*) from pg_policies where schemaname = 'wfo' and tablename in ('wfo_employee_bank_account', 'wfo_employee_tax_profile')) <> 10 then
    raise exception 'PEOPLE_DATA_POSTCHECK: expected 5 policies on each new table. Rolling back.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename in ('wfo_employee_bank_account', 'wfo_employee_tax_profile') and cmd = 'DELETE') then
    raise exception 'PEOPLE_DATA_POSTCHECK: a new table has a delete policy. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102100000', 'payroll_people_data');

commit;

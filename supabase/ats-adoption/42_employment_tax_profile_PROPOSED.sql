-- PROPOSED -- NOT APPLIED. Payroll program, file 42 (checklist C5): employment columns, an effective-dated tax profile for the US and India, US bank fields, and the profile-completion policy.
-- Requirement IDs: EP-05 (structure), TAX-03 (inputs), CUR-06, RBAC-05. Records itself in supabase_migrations.schema_migrations as 20261112110000 (name employment_tax_profile).
-- Apply AFTER file 41 (20261112100000) and BEFORE file 54. Structure only: no function is replaced here, so every existing screen and function keeps working until file 54.
--
-- WHAT IT ADDS
--   A  wfo.wfo_employee            worker_type ('employee' | 'contractor'), us_tax_class ('W2' | '1099'), tax_residence_state (a generic region code, for example 'AZ' or 'KA').
--                                  worker_type is backfilled ONLY where wfo_employee.employment_type is exactly 'employee' or 'contractor'; 'intern' and anything else stay NULL for the owner (listed by VERIFY).
--                                  us_tax_class and tax_residence_state are never guessed. "One active employment per person per legal entity" already holds: there is one employee row per person (file 41 added its entity).
--   B  wfo.wfo_employee_tax_profile  becomes EFFECTIVE-DATED and country-shaped. The "one row per employee" unique constraint is replaced by: one OPEN row per employee, and a trigger that refuses overlapping periods.
--        country_code char(2) NOT NULL default 'IN' (every existing row is a PAN row: India),  effective_from (backfilled from created_at), effective_to.
--        US:    filing_status ('single' | 'mfj' | 'hoh'; Head of Household is 'hoh'), w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income, w4_deductions, w4_extra_withholding,
--               state_code (generic: 'AZ' today, any state later) and state_election_percent (generic: the Arizona A-4 election is a chosen percentage; no allowed value or rate is stored here).
--        India: pan_enc / pan_last4 / tax_regime (already there), pf_eligible, esi_eligible, pt_state_code, nps_opt_in.
--        A check keeps the two shapes apart: a US row has no PAN or regime, an India row has no W-4 or state election. Adding another US state later needs NO column and no rework.
--   C  wfo.wfo_employee_bank_account  gets the US fields: country_code (default 'IN'), routing_number_enc (encrypted exactly like the account number), routing_last4, account_type ('checking' | 'savings').
--        ifsc becomes nullable; a check requires an IFSC for India and a routing number plus account type for the US. Only last four digits are readable after saving; the encrypted routing number is
--        not granted to anyone. No verification column: that waits for CR-1.
--   D  wfo.wfo_profile_completion_policy (organization_id, item_code, required, weight, active), unique (organization_id, item_code). Read only through functions (file 54); no rows are seeded here.
--
-- WHAT DOES NOT CHANGE: the old save functions (fn_wfo_save_employee_tax_profile and _bank_account), their policies, the compensation tables, the generator, any grant to a role. While file 54 is not applied,
-- the old tax save keeps writing the single India row it always wrote. File 54 replaces both save functions (they stay callable with the same signatures).
--
-- WHY TRIGGERS AND NOT EXCLUSION CONSTRAINTS: btree_gist is available but not installed (C1 audit, 10 Nov), so period overlap is refused by a trigger. Installing the extension is an owner choice for later.
--
-- Errors: 23514 (overlapping period, an end before its start, a row that mixes the US and India shapes), 23505 (a second open row).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_n integer;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112110000') then
    raise exception 'C5_DRIFT: ledger row 20261112110000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112100000') then
    raise exception 'C5_DRIFT: file 41 (ledger 20261112100000) is not applied; apply it first. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_employee', 'wfo.wfo_employee_tax_profile', 'wfo.wfo_employee_bank_account', 'admin.organization'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'C5_DRIFT: missing tables: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'employment_type')
     or not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_tax_profile' and column_name = 'pan_enc')
     or not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_bank_account' and column_name = 'account_number_enc') then
    raise exception 'C5_DRIFT: a column this file builds on is missing. Nothing was changed.';
  end if;
  -- ifsc must still be NOT NULL (this file relaxes it) and the tax profile must still carry its one-row-per-employee unique constraint (this file replaces it).
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_bank_account' and column_name = 'ifsc' and is_nullable = 'NO') then
    raise exception 'C5_DRIFT: wfo_employee_bank_account.ifsc is not NOT NULL any more. Nothing was changed.';
  end if;
  select count(*) into v_n from pg_constraint c
   where c.conrelid = 'wfo.wfo_employee_tax_profile'::regclass and c.contype = 'u'
     and c.conkey = array[(select attnum from pg_attribute where attrelid = c.conrelid and attname = 'employee_id')];
  if v_n <> 1 then
    raise exception 'C5_DRIFT: expected exactly one unique constraint on wfo_employee_tax_profile(employee_id), found %. Nothing was changed.', v_n;
  end if;
  foreach v_t in array array['worker_type', 'us_tax_class', 'tax_residence_state'] loop
    if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = v_t) then
      raise exception 'C5_DRIFT: wfo_employee.% already exists. Nothing was changed.', v_t;
    end if;
  end loop;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_tax_profile' and column_name in ('country_code', 'effective_from', 'filing_status', 'state_code'))
     or exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_bank_account' and column_name in ('country_code', 'routing_number_enc', 'account_type'))
     or to_regclass('wfo.wfo_profile_completion_policy') is not null or to_regprocedure('wfo.fn_wfo_tax_profile_guard()') is not null then
    raise exception 'C5_DRIFT: an object this file creates already exists. Nothing was changed.';
  end if;
end $preflight$;

-- A. Employment columns.
alter table wfo.wfo_employee
  add column worker_type text,
  add column us_tax_class text,
  add column tax_residence_state text;
alter table wfo.wfo_employee
  add constraint wfo_employee_worker_type_chk check (worker_type in ('employee', 'contractor')),
  add constraint wfo_employee_us_tax_class_chk check (us_tax_class in ('W2', '1099')),
  add constraint wfo_employee_tax_residence_state_chk check (tax_residence_state is null or tax_residence_state ~ '^[A-Z]{2}(-[A-Z0-9]{1,3})?$');
comment on column wfo.wfo_employee.worker_type is 'employee or contractor. Contractors never enter a salary run. NULL = not decided yet.';
update wfo.wfo_employee set worker_type = case lower(btrim(employment_type)) when 'contractor' then 'contractor' when 'employee' then 'employee' end
  where worker_type is null and lower(btrim(employment_type)) in ('contractor', 'employee');

-- B. Effective-dated, country-shaped tax profile.
alter table wfo.wfo_employee_tax_profile
  add column country_code char(2) not null default 'IN' check (country_code ~ '^[A-Z]{2}$'),
  add column effective_from date,
  add column effective_to date,
  add column filing_status text check (filing_status in ('single', 'mfj', 'hoh')),
  add column w4_step2_multiple_jobs boolean,
  add column w4_dependents_amount numeric(14, 2) check (w4_dependents_amount >= 0),
  add column w4_other_income numeric(14, 2) check (w4_other_income >= 0),
  add column w4_deductions numeric(14, 2) check (w4_deductions >= 0),
  add column w4_extra_withholding numeric(14, 2) check (w4_extra_withholding >= 0),
  add column state_code text check (state_code ~ '^[A-Z]{2}(-[A-Z0-9]{1,3})?$'),
  add column state_election_percent numeric(18, 8) check (state_election_percent >= 0 and state_election_percent <= 100),
  add column pf_eligible boolean,
  add column esi_eligible boolean,
  add column pt_state_code text check (pt_state_code ~ '^[A-Z]{2}(-[A-Z0-9]{1,3})?$'),
  add column nps_opt_in boolean;
update wfo.wfo_employee_tax_profile set effective_from = created_at::date where effective_from is null;
alter table wfo.wfo_employee_tax_profile alter column effective_from set not null, alter column effective_from set default current_date;
alter table wfo.wfo_employee_tax_profile
  add constraint wfo_employee_tax_profile_period_chk check (effective_to is null or effective_to >= effective_from),
  add constraint wfo_employee_tax_profile_country_shape_chk check (
    (country_code = 'IN' and filing_status is null and w4_step2_multiple_jobs is null and w4_dependents_amount is null and w4_other_income is null
       and w4_deductions is null and w4_extra_withholding is null and state_code is null and state_election_percent is null)
    or (country_code = 'US' and pan_enc is null and pan_last4 is null and tax_regime is null and pf_eligible is null and esi_eligible is null
       and pt_state_code is null and nps_opt_in is null)
    or country_code not in ('IN', 'US'));
do $swap$
declare v_name text;
begin
  select c.conname into v_name from pg_constraint c
   where c.conrelid = 'wfo.wfo_employee_tax_profile'::regclass and c.contype = 'u'
     and c.conkey = array[(select attnum from pg_attribute where attrelid = c.conrelid and attname = 'employee_id')];
  execute format('alter table wfo.wfo_employee_tax_profile drop constraint %I', v_name);
end $swap$;
create unique index ux_wfo_employee_tax_profile_open on wfo.wfo_employee_tax_profile (employee_id) where status and effective_to is null;
create index ix_wfo_employee_tax_profile_employee on wfo.wfo_employee_tax_profile (employee_id, effective_from);

create function wfo.fn_wfo_tax_profile_guard()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $fn$
begin
  if new.effective_to is not null and new.effective_to < new.effective_from then
    raise exception 'The end date cannot be before the start date.' using errcode = '23514';
  end if;
  if new.status and exists (
       select 1 from wfo.wfo_employee_tax_profile t
        where t.employee_id = new.employee_id and t.status and t.tax_profile_id <> new.tax_profile_id
          and daterange(t.effective_from, t.effective_to, '[]') && daterange(new.effective_from, new.effective_to, '[]')) then
    raise exception 'Another tax profile already covers part of that period. End it first, or choose a later start date.' using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function wfo.fn_wfo_tax_profile_guard() from public, anon, authenticated;
create trigger trg_wfo_tax_profile_guard before insert or update of employee_id, effective_from, effective_to, status on wfo.wfo_employee_tax_profile
  for each row execute function wfo.fn_wfo_tax_profile_guard();

grant select (country_code, effective_from, effective_to, filing_status, w4_step2_multiple_jobs, w4_dependents_amount, w4_other_income, w4_deductions, w4_extra_withholding,
              state_code, state_election_percent, pf_eligible, esi_eligible, pt_state_code, nps_opt_in)
  on wfo.wfo_employee_tax_profile to authenticated;
comment on table wfo.wfo_employee_tax_profile is 'One row per period per person, never deleted. Current = effective_from <= today and (effective_to is null or effective_to >= today). PAN is ciphertext; only the last four are readable.';

-- C. US bank fields, encrypted like the account number.
alter table wfo.wfo_employee_bank_account
  add column country_code char(2) not null default 'IN' check (country_code ~ '^[A-Z]{2}$'),
  add column routing_number_enc bytea,
  add column routing_last4 text check (routing_last4 is null or char_length(routing_last4) = 4),
  add column account_type text check (account_type in ('checking', 'savings'));
alter table wfo.wfo_employee_bank_account alter column ifsc drop not null;
alter table wfo.wfo_employee_bank_account add constraint wfo_employee_bank_account_country_shape_chk check (
  (country_code = 'IN' and ifsc is not null and routing_number_enc is null and routing_last4 is null and account_type is null)
  or (country_code = 'US' and ifsc is null and routing_number_enc is not null and routing_last4 is not null and account_type is not null)
  or country_code not in ('IN', 'US'));
grant select (country_code, routing_last4, account_type) on wfo.wfo_employee_bank_account to authenticated;

-- D. Profile-completion policy (read only through functions; no rows seeded).
create table wfo.wfo_profile_completion_policy (
  policy_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization (organization_id) on delete cascade,
  item_code text not null check (item_code in ('personal', 'contact', 'employment', 'compensation', 'leave_policy', 'bank', 'tax_profile', 'emergency_contact')),
  required boolean not null default true,
  weight integer not null default 1 check (weight >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by_auth_user_id uuid,
  updated_by_auth_user_id uuid,
  constraint wfo_profile_completion_policy_unique unique (organization_id, item_code)
);
alter table wfo.wfo_profile_completion_policy enable row level security;
revoke all on table wfo.wfo_profile_completion_policy from public, anon, authenticated;
comment on table wfo.wfo_profile_completion_policy is 'Which profile items count toward completion, per organization. Optional allowances and deductions are never items. Written and read through functions only.';

do $postcheck$
declare v_t text;
begin
  foreach v_t in array array['worker_type', 'us_tax_class', 'tax_residence_state'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = v_t) then
      raise exception 'C5_POSTCHECK: wfo_employee.% was not created. Rolling back.', v_t;
    end if;
  end loop;
  if exists (select 1 from wfo.wfo_employee_tax_profile where effective_from is null or country_code is null) then
    raise exception 'C5_POSTCHECK: a tax profile row has no period or country. Rolling back.';
  end if;
  if (select count(*) from (select employee_id from wfo.wfo_employee_tax_profile where status and effective_to is null group by 1 having count(*) > 1) x) > 0 then
    raise exception 'C5_POSTCHECK: an employee has two open tax profiles. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'wfo.wfo_profile_completion_policy', 'select') or has_table_privilege('anon', 'wfo.wfo_profile_completion_policy', 'select')
     or has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'routing_number_enc', 'select')
     or has_column_privilege('authenticated', 'wfo.wfo_employee_bank_account', 'account_number_enc', 'select')
     or has_column_privilege('authenticated', 'wfo.wfo_employee_tax_profile', 'pan_enc', 'select') then
    raise exception 'C5_POSTCHECK: a ciphertext column or the policy table is readable by authenticated or anon. Rolling back.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'wfo.wfo_profile_completion_policy'::regclass) then
    raise exception 'C5_POSTCHECK: row level security is not on for wfo_profile_completion_policy. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112110000', 'employment_tax_profile');

commit;

-- PROPOSED -- NOT APPLIED. Payroll program, file 43 (checklist C6): the pay-component catalog, compensation-line columns, an insert-only pay history, and the catalog functions.
-- Requirement IDs: CMP-03, CMP-04, CMP-05, CMP-07 (structure), SET-03 (structure), SET-04, RBAC-05, item 13 (optional PF wage cap).
-- Records itself in supabase_migrations.schema_migrations as 20261112120000 (name pay_component_catalog). Apply AFTER files 41 and 42. No existing function is replaced; the generator is untouched.
--
-- MAP FIRST, ADD ONLY WHAT HAS NO EQUIVALENT (the build prompt's names against the live columns, DB-FACTS 10 Nov):
--   code, name, category        -> component_type (stable key), component_label, component_category          (existing)
--   calc_type, percent, fixed   -> calculation_method, percentage, fixed_amount                              (existing; the CHECK is extended, not replaced by a second column)
--   legal entity, currency      -> legal_entity_uuid, currency_code (file 41)
--   effective dates, active     -> effective_from, effective_to, is_active                                    (existing)
--   statutory, employer share   -> is_statutory, statutory_code, borne_by                                      (existing)
-- ADDED to wfo.wfo_payroll_component_config: code (nullable, stable catalog code; filled by C12), base_code, taxable, pre_tax, recurring, proratable, proration_rule, eligibility (jsonb), gl_account_role (text now;
--   a foreign key comes with C10), is_custom, cap_amount (item 13: an optional ceiling the calculation applies to the base; NULL = none). The category CHECK gains allowance, variable, reimbursement and
--   employer_contribution; the method CHECK gains percent_of_base, balance_of_gross, rule and hourly. Both are replaced by new constraints whose OLD definitions are saved in wfo.c6_check_backup so the rollback restores them exactly.
--   Existing rows are NOT rewritten, and the generator (which loads only 'earning' and 'deduction' rows with fixed, percentage_of_basic or percentage_of_gross) ignores the new values until file 51.
-- ADDED to wfo.wfo_employee_compensation: frequency ('monthly','annual','hourly','per_period','one_time') and source ('manual','import','migration'), both NULL for existing rows (not guessed).
--   The salary key: live payroll rows use `basic`; `base_salary` exists only on ATS offers (C1 audit), so there is one key and no column is added for it.
--   A compensation line's currency must equal its person's legal entity currency once the person has an entity (23514, the catalogue message); rows without an entity are unaffected.
-- ADDED: wfo.wfo_compensation_change, the insert-only pay history. A trigger writes a row for every insert and for every update that changes an amount, a period, a status, a currency or a type. Existing lines get one
--   'baseline' row each (their current state, with the reason they already carry), so the history starts complete. The table is not readable by any role directly (functions only, file 54); it has no foreign keys,
--   so deleting an organization is never blocked; the rows of a deleted organization stay (the organization-delete function is not changed here, an owner decision for later).
-- FUNCTIONS (SECURITY DEFINER, authenticated only; organization, session and privilege rechecked in each):
--   wfo.fn_pay_component_save(p_organization_id bigint, p_payload jsonb) -> jsonb     CREATE or UPDATE on MFIN_PAYROLL_SETUP. Editing an active component ends it the day before the new start and inserts a new version.
--   wfo.fn_pay_component_set_active(p_organization_id bigint, p_config_id uuid, p_active boolean) -> jsonb     UPDATE on MFIN_PAYROLL_SETUP.
--   wfo.fn_pay_components_list(p_organization_id bigint, p_legal_entity uuid default null, p_category text default null) -> jsonb     READ on MFIN_PAYROLL_SETUP or WFO_HR_EMP_COMPENSATION (HR picks from the catalog).
-- Nothing stores a rate: a percentage or an amount is data the person types, with its dates; verified statutory rates live in the rule tables (C7).
--
-- Errors: 28000 (session), 42501 (other organization, no privilege), 23514 (invalid input, currency mismatch, overlapping versions), 23505 (a version for that code already starts that day), P0002 (no such component).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_n integer;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261112120000') then
    raise exception 'C6_DRIFT: ledger row 20261112120000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261112110000') then
    raise exception 'C6_DRIFT: file 42 (ledger 20261112110000) is not applied; apply files 41 and 42 first. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_payroll_component_config', 'wfo.wfo_employee_compensation', 'wfo.wfo_employee', 'mfin.legal_entity', 'admin.organization'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then raise exception 'C6_DRIFT: missing tables: %. Nothing was changed.', array_to_string(v_missing, ', '); end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'C6_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_payroll_component_config' and column_name = 'legal_entity_uuid')
     or not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'legal_entity_uuid') then
    raise exception 'C6_DRIFT: legal_entity_uuid (file 41) is missing. Nothing was changed.';
  end if;
  -- exactly one CHECK on each of the two columns this file extends
  select count(*) into v_n from pg_constraint where conrelid = 'wfo.wfo_payroll_component_config'::regclass and contype = 'c' and pg_get_constraintdef(oid) ~ 'component_category';
  if v_n <> 1 then raise exception 'C6_DRIFT: expected exactly one CHECK on component_category, found %. Nothing was changed.', v_n; end if;
  select count(*) into v_n from pg_constraint where conrelid = 'wfo.wfo_payroll_component_config'::regclass and contype = 'c' and pg_get_constraintdef(oid) ~ 'calculation_method';
  if v_n <> 1 then raise exception 'C6_DRIFT: expected exactly one CHECK on calculation_method, found %. Nothing was changed.', v_n; end if;
  foreach v_t in array array['code', 'base_code', 'taxable', 'pre_tax', 'recurring', 'proratable', 'proration_rule', 'eligibility', 'gl_account_role', 'is_custom', 'cap_amount'] loop
    if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_payroll_component_config' and column_name = v_t) then
      raise exception 'C6_DRIFT: wfo_payroll_component_config.% already exists. Nothing was changed.', v_t;
    end if;
  end loop;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_compensation' and column_name in ('frequency', 'source'))
     or to_regclass('wfo.wfo_compensation_change') is not null or to_regclass('wfo.c6_check_backup') is not null
     or to_regprocedure('wfo.fn_pay_component_save(bigint,jsonb)') is not null or to_regprocedure('wfo.fn_pay_components_list(bigint,uuid,text)') is not null
     or to_regprocedure('wfo.fn_pay_component_set_active(bigint,uuid,boolean)') is not null then
    raise exception 'C6_DRIFT: an object this file creates already exists. Nothing was changed.';
  end if;
  -- every existing row must already fit the stricter shape this file adds
  if exists (select 1 from wfo.wfo_payroll_component_config where effective_to is not null and effective_to < effective_from) then
    raise exception 'C6_DRIFT: a component row ends before it starts. Nothing was changed.';
  end if;
end $preflight$;

-- A. Save the two CHECKs this file replaces, then replace them with wider ones.
create table wfo.c6_check_backup (table_name text not null, constraint_name text not null, definition text not null, primary key (table_name, constraint_name));
revoke all on table wfo.c6_check_backup from public, anon, authenticated;
insert into wfo.c6_check_backup (table_name, constraint_name, definition)
  select 'wfo_payroll_component_config', c.conname, pg_get_constraintdef(c.oid) from pg_constraint c
   where c.conrelid = 'wfo.wfo_payroll_component_config'::regclass and c.contype = 'c' and (pg_get_constraintdef(c.oid) ~ 'component_category' or pg_get_constraintdef(c.oid) ~ 'calculation_method');
do $swap$
declare v_name text;
begin
  for v_name in select constraint_name from wfo.c6_check_backup where table_name = 'wfo_payroll_component_config' loop
    execute format('alter table wfo.wfo_payroll_component_config drop constraint %I', v_name);
  end loop;
end $swap$;
alter table wfo.wfo_payroll_component_config
  add constraint wfo_payroll_component_config_category_chk check (component_category in ('earning', 'allowance', 'variable', 'reimbursement', 'deduction', 'employer_contribution')),
  add constraint wfo_payroll_component_config_method_chk check (calculation_method in ('fixed', 'percentage_of_basic', 'percentage_of_gross', 'percent_of_base', 'balance_of_gross', 'slab', 'rule', 'hourly', 'manual'));

-- B. Catalog columns.
alter table wfo.wfo_payroll_component_config
  add column code text check (code ~ '^[A-Z][A-Z0-9_]{1,39}$'),
  add column base_code text check (base_code ~ '^[A-Z][A-Z0-9_]{1,39}$'),
  add column taxable boolean,
  add column pre_tax boolean,
  add column recurring boolean,
  add column proratable boolean,
  add column proration_rule text check (proration_rule in ('calendar_days', 'working_days', 'none')),
  add column eligibility jsonb check (eligibility is null or jsonb_typeof(eligibility) = 'object'),
  add column gl_account_role text check (gl_account_role ~ '^[A-Z][A-Z0-9_]{1,59}$'),
  add column is_custom boolean not null default false,
  add column cap_amount numeric(14, 2) check (cap_amount >= 0),
  add constraint wfo_payroll_component_config_period_chk check (effective_to is null or effective_to >= effective_from),
  add constraint wfo_payroll_component_config_base_chk check (calculation_method <> 'percent_of_base' or base_code is not null);
create index ix_wfo_payroll_component_config_code on wfo.wfo_payroll_component_config (organization_id, code) where code is not null;
comment on column wfo.wfo_payroll_component_config.cap_amount is 'Optional ceiling applied to the calculation base before the percentage (for example a provident-fund wage ceiling). NULL = no cap. Read by the calculation engine (file 51).';

create function wfo.fn_wfo_component_version_guard()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $fn$
begin
  if new.code is not null and new.is_active and exists (
       select 1 from wfo.wfo_payroll_component_config c
        where c.organization_id = new.organization_id and c.code = new.code and c.is_active and c.config_id <> new.config_id
          and coalesce(c.legal_entity_uuid, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(new.legal_entity_uuid, '00000000-0000-0000-0000-000000000000'::uuid)
          and daterange(c.effective_from, c.effective_to, '[]') && daterange(new.effective_from, new.effective_to, '[]')) then
    raise exception 'Another active version of % already covers part of that period. End it first, or choose a later start date.', new.code using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function wfo.fn_wfo_component_version_guard() from public, anon, authenticated;
create trigger trg_wfo_component_version_guard before insert or update of code, organization_id, legal_entity_uuid, effective_from, effective_to, is_active on wfo.wfo_payroll_component_config
  for each row execute function wfo.fn_wfo_component_version_guard();

-- C. Compensation-line columns and the currency guard.
alter table wfo.wfo_employee_compensation
  add column frequency text check (frequency in ('monthly', 'annual', 'hourly', 'per_period', 'one_time')),
  add column source text check (source in ('manual', 'import', 'migration'));

create function wfo.fn_wfo_compensation_currency_guard()
returns trigger
language plpgsql
security definer
set search_path = wfo, mfin, pg_temp
as $fn$
declare v_ccy text; v_code text; v_first text;
begin
  select le.functional_currency_code, le.legal_entity_code, e.first_name into v_ccy, v_code, v_first
    from wfo.wfo_employee e join mfin.legal_entity le on le.id = e.legal_entity_uuid where e.employee_id = new.employee_id;
  if v_ccy is not null and nullif(btrim(new.currency_code), '') is not null and btrim(new.currency_code) <> btrim(v_ccy) then
    raise exception '%''s pay is set in %, but % pays in %. Change the pay currency or move % to the right legal entity.',
      coalesce(v_first, 'This person'), btrim(new.currency_code), v_code, btrim(v_ccy), coalesce(v_first, 'them') using errcode = '23514';
  end if;
  return new;
end;
$fn$;
revoke all on function wfo.fn_wfo_compensation_currency_guard() from public, anon, authenticated;
create trigger trg_wfo_compensation_currency_guard before insert or update of currency_code, employee_id on wfo.wfo_employee_compensation
  for each row execute function wfo.fn_wfo_compensation_currency_guard();

-- D. The insert-only pay history.
create table wfo.wfo_compensation_change (
  change_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_id uuid not null,
  compensation_id uuid,
  component text not null,
  event text not null check (event in ('baseline', 'insert', 'update')),
  old_amount numeric(14, 2),
  new_amount numeric(14, 2),
  currency_code text,
  old_effective_from date,
  new_effective_from date,
  old_effective_to date,
  new_effective_to date,
  reason text,
  changed_by_auth_user_id uuid,
  changed_at timestamptz not null default now(),
  approval_reference text
);
create index ix_wfo_compensation_change_org on wfo.wfo_compensation_change (organization_id, changed_at desc);
create index ix_wfo_compensation_change_employee on wfo.wfo_compensation_change (employee_id, changed_at desc);
alter table wfo.wfo_compensation_change enable row level security;
revoke all on table wfo.wfo_compensation_change from public, anon, authenticated;

create function wfo.fn_wfo_compensation_history()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $fn$
begin
  if tg_op = 'INSERT' then
    insert into wfo.wfo_compensation_change (organization_id, employee_id, compensation_id, component, event, new_amount, currency_code, new_effective_from, new_effective_to, reason, changed_by_auth_user_id)
    values (new.organization_id, new.employee_id, new.employee_compensation_id, new.compensation_type, 'insert', round(new.amount, 2), new.currency_code, new.effective_from, new.effective_to,
            new.change_reason, coalesce(new.updated_by_auth_user_id, new.created_by_auth_user_id, auth.uid()));
  elsif new.amount is distinct from old.amount or new.effective_from is distinct from old.effective_from or new.effective_to is distinct from old.effective_to
     or new.status is distinct from old.status or new.currency_code is distinct from old.currency_code or new.compensation_type is distinct from old.compensation_type then
    insert into wfo.wfo_compensation_change (organization_id, employee_id, compensation_id, component, event, old_amount, new_amount, currency_code, old_effective_from, new_effective_from,
                                             old_effective_to, new_effective_to, reason, changed_by_auth_user_id)
    values (new.organization_id, new.employee_id, new.employee_compensation_id, new.compensation_type, 'update', round(old.amount, 2), round(new.amount, 2), new.currency_code,
            old.effective_from, new.effective_from, old.effective_to, new.effective_to, new.change_reason, coalesce(new.updated_by_auth_user_id, auth.uid()));
  end if;
  return null;
end;
$fn$;
revoke all on function wfo.fn_wfo_compensation_history() from public, anon, authenticated;
create trigger trg_wfo_compensation_history after insert or update on wfo.wfo_employee_compensation for each row execute function wfo.fn_wfo_compensation_history();

create function wfo.fn_wfo_compensation_change_immutable()
returns trigger
language plpgsql
security definer
set search_path = wfo, pg_temp
as $fn$
begin
  raise exception 'Pay history cannot be changed or deleted.' using errcode = '42501';
end;
$fn$;
revoke all on function wfo.fn_wfo_compensation_change_immutable() from public, anon, authenticated;
create trigger trg_wfo_compensation_change_immutable before update or delete on wfo.wfo_compensation_change for each row execute function wfo.fn_wfo_compensation_change_immutable();

-- The baseline: one row per existing line, so the history starts complete. (Runs before the history trigger sees any change.)
insert into wfo.wfo_compensation_change (organization_id, employee_id, compensation_id, component, event, new_amount, currency_code, new_effective_from, new_effective_to, reason, changed_by_auth_user_id, changed_at)
select c.organization_id, c.employee_id, c.employee_compensation_id, c.compensation_type, 'baseline', round(c.amount, 2), c.currency_code, c.effective_from, c.effective_to,
       coalesce(nullif(btrim(c.change_reason), ''), 'Existing before pay history was kept'), c.created_by_auth_user_id, c.created_at
from wfo.wfo_employee_compensation c;

-- E. Catalog functions.
create function wfo.fn_pay_components_list(p_organization_id bigint, p_legal_entity uuid default null, p_category text default null)
returns jsonb
language plpgsql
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP', 'WFO_HR_EMP_COMPENSATION'], 'READ') then
    raise exception 'You do not have READ permission on the pay component catalog.' using errcode = '42501';
  end if;
  if p_category is not null and p_category not in ('earning', 'allowance', 'variable', 'reimbursement', 'deduction', 'employer_contribution') then
    raise exception 'Unknown category "%".', p_category using errcode = '23514';
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'config_id', c.config_id, 'code', c.code, 'label', c.component_label, 'category', c.component_category, 'calculation_method', c.calculation_method,
           'percentage', c.percentage, 'fixed_amount', c.fixed_amount, 'currency_code', c.currency_code, 'base_code', c.base_code, 'cap_amount', c.cap_amount,
           'taxable', c.taxable, 'pre_tax', c.pre_tax, 'recurring', c.recurring, 'proratable', c.proratable, 'proration_rule', c.proration_rule,
           'legal_entity_id', c.legal_entity_uuid, 'is_statutory', c.is_statutory, 'statutory_code', c.statutory_code, 'is_custom', c.is_custom,
           'effective_from', c.effective_from, 'effective_to', c.effective_to, 'is_active', c.is_active) order by c.display_order nulls last, c.component_label), '[]'::jsonb)
    into v_rows
  from wfo.wfo_payroll_component_config c
  where c.organization_id = p_organization_id and c.is_active and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date)
    and (p_legal_entity is null or c.legal_entity_uuid is null or c.legal_entity_uuid = p_legal_entity)
    and (p_category is null or c.component_category = p_category);
  return jsonb_build_object('components', v_rows);
end;
$fn$;
revoke all on function wfo.fn_pay_components_list(bigint, uuid, text) from public, anon;
grant execute on function wfo.fn_pay_components_list(bigint, uuid, text) to authenticated;

create function wfo.fn_pay_component_set_active(p_organization_id bigint, p_config_id uuid, p_active boolean)
returns jsonb
language plpgsql
security definer
set search_path = wfo, admin, pg_temp
as $fn$
declare v_row wfo.wfo_payroll_component_config;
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
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP'], 'UPDATE') then
    raise exception 'You do not have UPDATE permission on Payroll setup.' using errcode = '42501';
  end if;
  if p_active is null then raise exception 'Say whether the component is active.' using errcode = '23514'; end if;
  update wfo.wfo_payroll_component_config set is_active = p_active, updated_at = now(), updated_by = auth.uid()
   where config_id = p_config_id and organization_id = p_organization_id returning * into v_row;
  if not found then raise exception 'That pay component does not exist in this organization.' using errcode = 'P0002'; end if;
  return jsonb_build_object('config_id', v_row.config_id, 'code', v_row.code, 'is_active', v_row.is_active);
end;
$fn$;
revoke all on function wfo.fn_pay_component_set_active(bigint, uuid, boolean) from public, anon;
grant execute on function wfo.fn_pay_component_set_active(bigint, uuid, boolean) to authenticated;

create function wfo.fn_pay_component_save(p_organization_id bigint, p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = wfo, mfin, admin, pg_temp
as $fn$
declare
  v_key text; v_code text; v_label text; v_cat text; v_method text; v_pct numeric; v_fixed numeric; v_base text; v_cap numeric; v_from date; v_entity uuid; v_ccy text;
  v_prorule text; v_role text; v_stat text; v_borne text; v_elig jsonb; v_cur wfo.wfo_payroll_component_config; v_new wfo.wfo_payroll_component_config; v_exists boolean;
  v_bool_taxable boolean; v_bool_pretax boolean; v_bool_rec boolean; v_bool_prorata boolean;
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
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'Send the component as an object.' using errcode = '23514';
  end if;
  for v_key in select jsonb_object_keys(p_payload) loop
    if v_key not in ('code', 'label', 'category', 'calculationMethod', 'percentage', 'fixedAmount', 'baseCode', 'capAmount', 'taxable', 'preTax', 'recurring', 'proratable',
                     'prorationRule', 'eligibility', 'glAccountRole', 'statutoryCode', 'borneBy', 'legalEntityId', 'currencyCode', 'effectiveFrom', 'isCustom') then
      raise exception 'Unknown field "%".', v_key using errcode = '23514';
    end if;
  end loop;
  begin
    v_from := (p_payload ->> 'effectiveFrom')::date;
    v_pct := nullif(p_payload ->> 'percentage', '')::numeric;
    v_fixed := nullif(p_payload ->> 'fixedAmount', '')::numeric;
    v_cap := nullif(p_payload ->> 'capAmount', '')::numeric;
    v_entity := nullif(p_payload ->> 'legalEntityId', '')::uuid;
    v_bool_taxable := (p_payload ->> 'taxable')::boolean; v_bool_pretax := (p_payload ->> 'preTax')::boolean;
    v_bool_rec := (p_payload ->> 'recurring')::boolean; v_bool_prorata := (p_payload ->> 'proratable')::boolean;
  exception when others then
    raise exception 'A date, number, id or yes/no field is not valid.' using errcode = '23514';
  end;
  v_code := upper(btrim(coalesce(p_payload ->> 'code', '')));
  v_label := nullif(btrim(coalesce(p_payload ->> 'label', '')), '');
  v_cat := lower(btrim(coalesce(p_payload ->> 'category', '')));
  v_method := lower(btrim(coalesce(p_payload ->> 'calculationMethod', '')));
  v_base := nullif(upper(btrim(coalesce(p_payload ->> 'baseCode', ''))), '');
  v_ccy := nullif(upper(btrim(coalesce(p_payload ->> 'currencyCode', ''))), '');
  v_prorule := nullif(lower(btrim(coalesce(p_payload ->> 'prorationRule', ''))), '');
  v_role := nullif(upper(btrim(coalesce(p_payload ->> 'glAccountRole', ''))), '');
  v_stat := nullif(upper(btrim(coalesce(p_payload ->> 'statutoryCode', ''))), '');
  v_borne := nullif(lower(btrim(coalesce(p_payload ->> 'borneBy', ''))), '');
  v_elig := p_payload -> 'eligibility';
  if v_code !~ '^[A-Z][A-Z0-9_]{1,39}$' then raise exception 'Enter a code of capital letters, digits and underscores, for example SPL_ALLOW.' using errcode = '23514'; end if;
  if v_label is null then raise exception 'Enter the component name.' using errcode = '23514'; end if;
  if v_cat not in ('earning', 'allowance', 'variable', 'reimbursement', 'deduction', 'employer_contribution') then raise exception 'Choose a category.' using errcode = '23514'; end if;
  if v_method not in ('fixed', 'percentage_of_basic', 'percentage_of_gross', 'percent_of_base', 'balance_of_gross', 'slab', 'rule', 'hourly', 'manual') then raise exception 'Choose how the amount is calculated.' using errcode = '23514'; end if;
  if v_from is null then raise exception 'Enter the date this version applies from.' using errcode = '23514'; end if;
  if v_method = 'fixed' and (v_fixed is null or v_fixed < 0) then raise exception 'A fixed component needs an amount of 0 or more.' using errcode = '23514'; end if;
  if v_method in ('percentage_of_basic', 'percentage_of_gross', 'percent_of_base') and (v_pct is null or v_pct < 0 or v_pct > 100) then raise exception 'A percentage component needs a percentage from 0 to 100.' using errcode = '23514'; end if;
  if v_method = 'percent_of_base' and v_base is null then raise exception 'Say which component the percentage applies to (base code).' using errcode = '23514'; end if;
  if v_cap is not null and v_cap < 0 then raise exception 'The cap cannot be negative.' using errcode = '23514'; end if;
  if v_prorule is not null and v_prorule not in ('calendar_days', 'working_days', 'none') then raise exception 'Choose calendar days, working days or none for proration.' using errcode = '23514'; end if;
  if v_borne is not null and v_borne not in ('employee', 'employer') then raise exception 'Borne by must be employee or employer.' using errcode = '23514'; end if;
  if v_elig is not null and jsonb_typeof(v_elig) <> 'object' then raise exception 'Eligibility must be an object.' using errcode = '23514'; end if;
  if v_entity is not null and not exists (select 1 from mfin.legal_entity le where le.id = v_entity and le.organization_id = p_organization_id) then
    raise exception 'That legal entity belongs to another organization.' using errcode = '23514';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('pay_component:' || p_organization_id::text || ':' || v_code, 0));
  select * into v_cur from wfo.wfo_payroll_component_config c
   where c.organization_id = p_organization_id and c.code = v_code and c.is_active
     and coalesce(c.legal_entity_uuid, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(v_entity, '00000000-0000-0000-0000-000000000000'::uuid)
     and c.effective_from <= v_from and (c.effective_to is null or c.effective_to >= v_from)
   order by c.effective_from desc limit 1;
  v_exists := found;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_SETUP'], case when v_exists then 'UPDATE' else 'CREATE' end) then
    raise exception 'You do not have % permission on Payroll setup.', case when v_exists then 'UPDATE' else 'CREATE' end using errcode = '42501';
  end if;
  if v_exists then
    if v_from <= v_cur.effective_from then
      raise exception 'A version of % already starts on or after that date. Choose a later date.', v_code using errcode = '23505';
    end if;
    update wfo.wfo_payroll_component_config set effective_to = v_from - 1, updated_at = now(), updated_by = auth.uid() where config_id = v_cur.config_id;
  end if;
  insert into wfo.wfo_payroll_component_config (organization_id, legal_entity_uuid, code, component_category, component_type, component_label, description, calculation_method, percentage, fixed_amount,
        borne_by, is_statutory, statutory_code, effective_from, is_active, display_order, base_code, cap_amount, taxable, pre_tax, recurring, proratable, proration_rule, eligibility, gl_account_role,
        is_custom, currency_code, created_by, updated_by)
  values (p_organization_id, v_entity, v_code, v_cat, coalesce(v_cur.component_type, 'other'), v_label, v_cur.description, v_method, v_pct, v_fixed,
        coalesce(v_borne, v_cur.borne_by, case when v_cat = 'employer_contribution' then 'employer' else 'employee' end), v_stat is not null, v_stat, v_from, true, v_cur.display_order,
        v_base, v_cap, v_bool_taxable, v_bool_pretax, v_bool_rec, v_bool_prorata, v_prorule, v_elig, v_role,
        coalesce((p_payload ->> 'isCustom')::boolean, v_cur.is_custom, false), v_ccy, auth.uid(), auth.uid())
  returning * into v_new;
  return jsonb_build_object('config_id', v_new.config_id, 'code', v_new.code, 'label', v_new.component_label, 'category', v_new.component_category, 'effective_from', v_new.effective_from,
                            'replaced_config_id', case when v_exists then v_cur.config_id else null end);
end;
$fn$;
revoke all on function wfo.fn_pay_component_save(bigint, jsonb) from public, anon;
grant execute on function wfo.fn_pay_component_save(bigint, jsonb) to authenticated;

do $postcheck$
declare v_f text;
begin
  foreach v_f in array array['wfo.fn_pay_component_save(bigint,jsonb)', 'wfo.fn_pay_component_set_active(bigint,uuid,boolean)', 'wfo.fn_pay_components_list(bigint,uuid,text)'] loop
    if not (select prosecdef from pg_proc where oid = to_regprocedure(v_f)) or has_function_privilege('anon', to_regprocedure(v_f), 'execute') or has_function_privilege('public', to_regprocedure(v_f), 'execute')
       or not has_function_privilege('authenticated', to_regprocedure(v_f), 'execute') then
      raise exception 'C6_POSTCHECK: security definer or execute grants on % are wrong. Rolling back.', v_f;
    end if;
  end loop;
  if has_table_privilege('authenticated', 'wfo.wfo_compensation_change', 'select') or has_table_privilege('anon', 'wfo.wfo_compensation_change', 'select')
     or has_table_privilege('authenticated', 'wfo.c6_check_backup', 'select') then
    raise exception 'C6_POSTCHECK: the pay history or the check backup is readable by a role. Rolling back.';
  end if;
  if (select count(*) from wfo.wfo_compensation_change where event = 'baseline') <> (select count(*) from wfo.wfo_employee_compensation) then
    raise exception 'C6_POSTCHECK: the baseline history does not have one row per existing compensation line. Rolling back.';
  end if;
  if (select count(*) from wfo.c6_check_backup) <> 2 then
    raise exception 'C6_POSTCHECK: the two replaced CHECK definitions were not saved. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261112120000', 'pay_component_catalog');

commit;

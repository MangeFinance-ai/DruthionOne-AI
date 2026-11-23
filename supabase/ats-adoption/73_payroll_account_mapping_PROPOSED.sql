-- PROPOSED -- NOT APPLIED. Payroll account roles and per-entity account mapping (file 73 of the payroll-to-ledger fix; spec sections 7.1 and 8.1).
-- Records itself in supabase_migrations.schema_migrations as 20261119073000 (name payroll_account_mapping). Apply AFTER file 72 and any live ledger row up to 20261118022744.
-- Re-check the version against the live latest at apply time: it must be GREATER than the live latest, or change it here first (nothing else in the file depends on the number).
-- Replaces: nothing (no existing function is edited, so there is no md5 baseline to restate). Drops: none.
-- Creates:
--   tables     mfin.payroll_account_role (system vocabulary, 7 seeded rows), mfin.payroll_account_map (one active row per entity + role + key; history kept as INACTIVE rows)
--   functions  mfin.fn_mfin_payroll_account_refusal(uuid,uuid,text)        INTERNAL, no grant. One test of "may this account take payroll postings?" shared by the trigger and the list.
--              mfin.fn_mfin_payroll_account_map_guard()                     INTERNAL trigger function, no grant.
--              mfin.fn_mfin_payroll_account_map_list(uuid)                  interface MFIN_PAYROLL_SETUP, READ.
--              mfin.fn_mfin_payroll_account_map_save(uuid, jsonb)           interface MFIN_PAYROLL_SETUP, UPDATE.
--              mfin.fn_mfin_payroll_account_map_readiness(uuid)             interface MFIN_PAYROLL_SETUP, READ.
--   trigger    trg_mfin_payroll_account_map_guard (BEFORE INSERT OR UPDATE OR DELETE) on mfin.payroll_account_map
-- Errors used: 28000 (session), 42501 (permission, wrong organization), P0002 (not found), 23514 (rule violated), 22023 (unknown payload key).
-- NO account id, rate, slab or tax number is seeded: the seven role rows are vocabulary only (spec hard rule 5). Mapping rows are entered by an administrator on the Setup screen.
-- Deviations from the spec text, stated so they can be refused:
--   (1) mfin.payroll_account_role carries no organization_id (it is global vocabulary, as the spec's own DDL shows), so it has the must_change_password_guard policy only; mfin.payroll_account_map has both standing policies.
--   (2) The role table and the map table have NO grants to anon or authenticated (hard rule 19); everything is read and written through the three functions above.
-- [unverified] items this file relies on (the preflight below refuses, naming the item, if one is not true): mfin.account / mfin.chart_of_accounts / mfin.accounting_book / mfin.bank_account column names as listed in spec section 0.4 and Appendix A5;
--   wfo.wfo_payroll_component_config.(organization_id, statutory_code, is_active) and wfo.wfo_payroll_authority.(organization_id, statutory_codes, status, legal_entity_uuid), which the readiness function reads.
-- APPROVAL REQUIRED: the owner applies this file after a yes to this file. Claude Code never applies it. Run 73_payroll_account_mapping_SNAPSHOT.sql first.

begin;

do $preflight$
declare v_missing text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119073000') then
    raise exception 'PAY73_DRIFT: ledger row 20261119073000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119073000') then
    raise exception 'PAY73_DRIFT: a ledger row newer than 20261119073000 exists. Change this file''s version to be greater than the live latest. Nothing was changed.';
  end if;
  if to_regclass('mfin.payroll_account_role') is not null or to_regclass('mfin.payroll_account_map') is not null then
    raise exception 'PAY73_DRIFT: mfin.payroll_account_role or mfin.payroll_account_map already exists. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_payroll_account_map_list(uuid)') is not null
     or to_regprocedure('mfin.fn_mfin_payroll_account_map_save(uuid,jsonb)') is not null
     or to_regprocedure('mfin.fn_mfin_payroll_account_map_readiness(uuid)') is not null
     or to_regprocedure('mfin.fn_mfin_payroll_account_refusal(uuid,uuid,text)') is not null then
    raise exception 'PAY73_DRIFT: one of the new functions already exists. Nothing was changed.';
  end if;
  -- Helpers this file calls must exist with the signatures read in the repo.
  if to_regprocedure('mfin.fn_mfin_read_org(text)') is null or to_regprocedure('mfin.fn_mfin_write_org(text,text)') is null
     or to_regprocedure('mfin.fn_mfin_assert_payload_keys(jsonb,text[],text)') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null or to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception 'PAY73_DRIFT: a helper function (fn_mfin_read_org, fn_mfin_write_org, fn_mfin_assert_payload_keys, admin.fn_session_must_change_password, admin.fn_caller_organization_id) is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_PAYROLL_SETUP') then
    raise exception 'PAY73_DRIFT: interface MFIN_PAYROLL_SETUP does not exist. Nothing was changed.';
  end if;
  -- Columns read by the guard and the functions.
  select string_agg(x.t || '.' || x.c, ', ') into v_missing
    from (values
      ('mfin.legal_entity','id'), ('mfin.legal_entity','organization_id'), ('mfin.legal_entity','status'),
      ('mfin.chart_of_accounts','id'), ('mfin.chart_of_accounts','legal_entity_id'),
      ('mfin.account','id'), ('mfin.account','chart_of_accounts_id'), ('mfin.account','account_code'), ('mfin.account','account_name'),
      ('mfin.account','account_type_code'), ('mfin.account','status'), ('mfin.account','allow_posting'), ('mfin.account','control_account'),
      ('mfin.account','customer_required'), ('mfin.account','vendor_required'), ('mfin.account','project_required'), ('mfin.account','resource_required'),
      ('mfin.account','tax_code_required'), ('mfin.account','department_required'),
      ('mfin.accounting_book','legal_entity_id'), ('mfin.accounting_book','book_type'), ('mfin.accounting_book','status'),
      ('mfin.bank_account','legal_entity_id'), ('mfin.bank_account','gl_account_id'),
      ('wfo.wfo_payroll_authority','organization_id'), ('wfo.wfo_payroll_authority','statutory_codes'), ('wfo.wfo_payroll_authority','status'), ('wfo.wfo_payroll_authority','legal_entity_uuid'),
      ('wfo.wfo_payroll_component_config','organization_id'), ('wfo.wfo_payroll_component_config','statutory_code'), ('wfo.wfo_payroll_component_config','is_active')
    ) as x(t, c)
   where not exists (select 1 from information_schema.columns k where k.table_schema = split_part(x.t, '.', 1) and k.table_name = split_part(x.t, '.', 2) and k.column_name = x.c);
  if v_missing is not null then
    raise exception 'PAY73_DRIFT: expected column(s) not found: %. Nothing was changed.', v_missing;
  end if;
end $preflight$;

-- ───────────────────────────── tables ─────────────────────────────
create table mfin.payroll_account_role (
  role_code             text primary key check (role_code ~ '^[A-Z][A-Z0-9_]{1,59}$'),
  role_name             text not null,
  normal_side           text not null check (normal_side in ('DEBIT','CREDIT')),
  allowed_account_types text[] not null,
  keyed_by              text not null default 'NONE' check (keyed_by in ('NONE','STATUTORY_CODE','DEDUCTION_TYPE')),
  is_required           boolean not null default false,
  display_order         integer not null,
  description           text
);

insert into mfin.payroll_account_role (role_code, role_name, normal_side, allowed_account_types, keyed_by, is_required, display_order, description) values
  ('SALARY_EXPENSE',               'Salaries and wages',               'DEBIT',  array['EXPENSE','COST_OF_REVENUE'], 'NONE',           true,  10, 'Gross pay of every payslip.'),
  ('EMPLOYER_TAX_EXPENSE',         'Employer statutory contributions', 'DEBIT',  array['EXPENSE','COST_OF_REVENUE'], 'NONE',           false, 20, 'Employer-borne statutory lines. Needed when a run has any.'),
  ('EMPLOYER_BENEFIT_EXPENSE',     'Employer benefits and insurance',  'DEBIT',  array['EXPENSE','COST_OF_REVENUE'], 'NONE',           false, 30, 'Employer-borne lines with no statutory code. Needed when a run has any.'),
  ('PAYROLL_PAYABLE',              'Payroll payable (net pay)',        'CREDIT', array['LIABILITY'],                 'NONE',           true,  40, 'Control account: net pay owed to employees.'),
  ('STATUTORY_LIABILITY',          'Statutory liability',              'CREDIT', array['LIABILITY'],                 'STATUTORY_CODE', false, 50, 'Tax and contribution held for an authority. One row per statutory code in use.'),
  ('EMPLOYEE_RECOVERY_RECEIVABLE', 'Employee advances and loans',      'CREDIT', array['ASSET'],                     'DEDUCTION_TYPE', false, 60, 'Advances and loans recovered from pay (deduction type advance or loan).'),
  ('PAYROLL_OTHER_PAYABLE',        'Other payroll payable',            'CREDIT', array['LIABILITY'],                 'DEDUCTION_TYPE', false, 70, 'Other amounts held for third parties, and employer-borne accruals with no code.');

create table mfin.payroll_account_map (
  id              uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  legal_entity_id uuid   not null references mfin.legal_entity(id),
  role_code       text   not null references mfin.payroll_account_role(role_code),
  statutory_code  text   check (statutory_code ~ '^[A-Z][A-Z0-9_]{1,39}$'),
  deduction_type  text   check (deduction_type in ('pf_employee','pf_employer','pt','tds','advance','loan','other')),
  account_id      uuid   not null references mfin.account(id),
  status          text   not null default 'ACTIVE' check (status in ('ACTIVE','INACTIVE')),
  note            text,
  created_at timestamptz not null default now(), created_by uuid not null,
  updated_at timestamptz not null default now(), updated_by uuid not null
);
create unique index payroll_account_map_active_uq
  on mfin.payroll_account_map (legal_entity_id, role_code, coalesce(statutory_code,''), coalesce(deduction_type,''))
  where status = 'ACTIVE';
create index payroll_account_map_entity_ix on mfin.payroll_account_map (legal_entity_id, status);

alter table mfin.payroll_account_role enable row level security;
alter table mfin.payroll_account_map  enable row level security;

create policy must_change_password_guard on mfin.payroll_account_role as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);
create policy must_change_password_guard on mfin.payroll_account_map as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);
create policy active_organization_only on mfin.payroll_account_map as restrictive for all to authenticated
  using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()));
-- NO grant to anon or authenticated on either table (spec hard rule 19).

-- ─────────────────── the one test of "may this account take payroll postings?" ───────────────────
-- Returns NULL when the account is acceptable, else a plain sentence naming the account and the reason. p_role_code NULL skips the account-type test (used when listing candidates).
create function mfin.fn_mfin_payroll_account_refusal(p_account_id uuid, p_legal_entity_id uuid, p_role_code text)
returns text
language plpgsql stable security definer set search_path = mfin, admin, pg_temp as $f$
declare a mfin.account; v_chart_entity uuid; v_types text[]; v_name text;
begin
  select * into a from mfin.account where id = p_account_id;
  if not found then return 'That account does not exist.'; end if;
  v_name := a.account_code || ' ' || a.account_name;
  select c.legal_entity_id into v_chart_entity from mfin.chart_of_accounts c where c.id = a.chart_of_accounts_id;
  if v_chart_entity is distinct from p_legal_entity_id then
    return 'Account ' || v_name || ' is not in this legal entity''s chart of accounts.';
  end if;
  if a.status is distinct from 'ACTIVE' or a.allow_posting is distinct from true then
    return 'Account ' || v_name || ' is closed or does not accept postings.';
  end if;
  if a.control_account is distinct from false then
    return 'Account ' || v_name || ' is a control account (receivables or payables). Payroll cannot post to it because it would break that sub-ledger''s tie-out.';
  end if;
  if a.customer_required is distinct from false or a.vendor_required is distinct from false then
    return 'Account ' || v_name || ' requires a customer or a vendor on every line. Payroll lines carry neither.';
  end if;
  if a.project_required is distinct from false or a.resource_required is distinct from false then
    return 'Account ' || v_name || ' requires a project and a resource on every line. Payroll does not allocate cost to projects in this release.';
  end if;
  if p_role_code is not null then
    select r.allowed_account_types into v_types from mfin.payroll_account_role r where r.role_code = p_role_code;
    if v_types is null then return 'Unknown payroll account role ' || p_role_code || '.'; end if;
    if a.account_type_code is null or not (a.account_type_code = any (v_types)) then
      return 'Account ' || v_name || ' is a ' || coalesce(a.account_type_code, 'untyped') || ' account; role ' || p_role_code || ' needs one of: ' || array_to_string(v_types, ', ') || '.';
    end if;
  end if;
  return null;
end
$f$;
revoke all on function mfin.fn_mfin_payroll_account_refusal(uuid, uuid, text) from public, anon, authenticated;

-- ─────────────────────────────── the guard trigger ───────────────────────────────
create function mfin.fn_mfin_payroll_account_map_guard() returns trigger
language plpgsql security definer set search_path = mfin, admin, pg_temp as $f$
declare v_entity_org bigint; v_role mfin.payroll_account_role; v_why text;
begin
  if tg_op = 'DELETE' then
    raise exception 'A payroll account mapping is never deleted; set it to inactive so the history stays.' using errcode = '23514';
  end if;
  if tg_op = 'UPDATE' then
    -- History rows: only the status (to INACTIVE) and the audit columns may change.
    if new.organization_id is distinct from old.organization_id or new.legal_entity_id is distinct from old.legal_entity_id
       or new.role_code is distinct from old.role_code or new.statutory_code is distinct from old.statutory_code
       or new.deduction_type is distinct from old.deduction_type or new.account_id is distinct from old.account_id then
      raise exception 'A payroll account mapping cannot be edited. Save a new mapping for the same key; the old one becomes inactive.' using errcode = '23514';
    end if;
    if old.status = 'INACTIVE' and new.status = 'ACTIVE' then
      raise exception 'An inactive payroll account mapping cannot be reactivated. Save the mapping again instead.' using errcode = '23514';
    end if;
    return new;
  end if;
  -- INSERT. Inactive rows are history and are not re-tested.
  select le.organization_id into v_entity_org from mfin.legal_entity le where le.id = new.legal_entity_id;
  if v_entity_org is null or v_entity_org is distinct from new.organization_id then
    raise exception 'That legal entity does not belong to this organization.' using errcode = '42501';
  end if;
  select * into v_role from mfin.payroll_account_role where role_code = new.role_code;
  if v_role.keyed_by = 'STATUTORY_CODE' and (new.statutory_code is null or new.deduction_type is not null) then
    raise exception 'Role % needs a statutory code and no deduction type.', new.role_code using errcode = '23514';
  end if;
  if v_role.keyed_by = 'DEDUCTION_TYPE' and (new.deduction_type is null or new.statutory_code is not null) then
    raise exception 'Role % needs a deduction type and no statutory code.', new.role_code using errcode = '23514';
  end if;
  if v_role.keyed_by = 'NONE' and (new.statutory_code is not null or new.deduction_type is not null) then
    raise exception 'Role % takes neither a statutory code nor a deduction type.', new.role_code using errcode = '23514';
  end if;
  if new.role_code = 'EMPLOYEE_RECOVERY_RECEIVABLE' and new.deduction_type not in ('advance','loan') then
    raise exception 'Employee recovery receivable is only for deduction types advance and loan.' using errcode = '23514';
  end if;
  if new.status = 'ACTIVE' then
    v_why := mfin.fn_mfin_payroll_account_refusal(new.account_id, new.legal_entity_id, new.role_code);
    if v_why is not null then raise exception '%', v_why using errcode = '23514'; end if;
  end if;
  return new;
end
$f$;
revoke all on function mfin.fn_mfin_payroll_account_map_guard() from public, anon, authenticated;

create trigger trg_mfin_payroll_account_map_guard before insert or update or delete on mfin.payroll_account_map
  for each row execute function mfin.fn_mfin_payroll_account_map_guard();

-- ───────────────────────────── list (READ) ─────────────────────────────
create function mfin.fn_mfin_payroll_account_map_list(p_legal_entity_id uuid) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; v_le mfin.legal_entity;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_PAYROLL_SETUP');
  select * into v_le from mfin.legal_entity where id = p_legal_entity_id;
  if not found then raise exception 'That legal entity does not exist.' using errcode = 'P0002'; end if;
  if v_le.organization_id is distinct from v_org then raise exception 'That legal entity is not in your active organization.' using errcode = '42501'; end if;
  return jsonb_build_object(
    'legal_entity', jsonb_build_object('id', v_le.id, 'code', v_le.legal_entity_code, 'name', v_le.legal_name, 'currency_code', btrim(v_le.functional_currency_code)),
    'roles', coalesce((select jsonb_agg(jsonb_build_object(
        'role_code', r.role_code, 'role_name', r.role_name, 'normal_side', r.normal_side, 'allowed_account_types', to_jsonb(r.allowed_account_types),
        'keyed_by', r.keyed_by, 'is_required', r.is_required, 'description', r.description,
        'mappings', coalesce((select jsonb_agg(jsonb_build_object(
            'id', m.id, 'statutory_code', m.statutory_code, 'deduction_type', m.deduction_type, 'account_id', m.account_id,
            'account_code', a.account_code, 'account_name', a.account_name, 'note', m.note, 'updated_at', m.updated_at)
            order by m.statutory_code nulls first, m.deduction_type nulls first)
          from mfin.payroll_account_map m join mfin.account a on a.id = m.account_id
          where m.legal_entity_id = p_legal_entity_id and m.role_code = r.role_code and m.status = 'ACTIVE'), '[]'::jsonb))
        order by r.display_order) from mfin.payroll_account_role r), '[]'::jsonb),
    -- Every account in this entity's chart that passes the entity-level tests (the role's account-type test is applied by the screen from allowed_account_types).
    'candidate_accounts', coalesce((select jsonb_agg(jsonb_build_object(
        'id', a.id, 'account_code', a.account_code, 'account_name', a.account_name, 'account_type_code', a.account_type_code,
        'warnings', to_jsonb(array_remove(array[case when a.tax_code_required then 'This account asks for a tax code on every line; payroll lines carry none.' end,
                                                 case when a.department_required then 'This account asks for a department on every line; payroll lines carry none (department detail is kept on the posting detail).' end], null)))
        order by a.account_code)
      from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
      where c.legal_entity_id = p_legal_entity_id and mfin.fn_mfin_payroll_account_refusal(a.id, p_legal_entity_id, null) is null), '[]'::jsonb));
end
$f$;

-- ───────────────────────────── save (UPDATE) ─────────────────────────────
create function mfin.fn_mfin_payroll_account_map_save(p_legal_entity_id uuid, p_payload jsonb) returns jsonb
language plpgsql security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; v_le mfin.legal_entity; v_actor uuid := auth.uid(); v_role text; v_stat text; v_ded text; v_acc uuid; v_note text; v_old mfin.payroll_account_map; v_new uuid;
begin
  v_org := mfin.fn_mfin_write_org('MFIN_PAYROLL_SETUP', 'UPDATE');
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['role_code','statutory_code','deduction_type','account_id','note'], 'Payroll account mapping');
  select * into v_le from mfin.legal_entity where id = p_legal_entity_id;
  if not found then raise exception 'That legal entity does not exist.' using errcode = 'P0002'; end if;
  if v_le.organization_id is distinct from v_org then raise exception 'That legal entity is not in your active organization.' using errcode = '42501'; end if;
  if upper(v_le.status) <> 'ACTIVE' then raise exception 'That legal entity is not active.' using errcode = '23514'; end if;
  v_role := nullif(btrim(p_payload ->> 'role_code'), '');
  v_stat := upper(nullif(btrim(p_payload ->> 'statutory_code'), ''));
  v_ded  := nullif(btrim(p_payload ->> 'deduction_type'), '');
  v_acc  := nullif(btrim(p_payload ->> 'account_id'), '')::uuid;
  v_note := nullif(btrim(p_payload ->> 'note'), '');
  if v_role is null or v_acc is null then raise exception 'A role and an account are required.' using errcode = '23514'; end if;
  if not exists (select 1 from mfin.payroll_account_role where role_code = v_role) then raise exception 'Unknown payroll account role %.', v_role using errcode = 'P0002'; end if;
  perform pg_advisory_xact_lock(hashtextextended('payroll_map:' || p_legal_entity_id::text || ':' || v_role || ':' || coalesce(v_stat,'') || ':' || coalesce(v_ded,''), 0));
  select * into v_old from mfin.payroll_account_map m
   where m.legal_entity_id = p_legal_entity_id and m.role_code = v_role and coalesce(m.statutory_code,'') = coalesce(v_stat,'') and coalesce(m.deduction_type,'') = coalesce(v_ded,'') and m.status = 'ACTIVE';
  if found and v_old.account_id = v_acc then
    return jsonb_build_object('id', v_old.id, 'unchanged', true);
  end if;
  if found then
    update mfin.payroll_account_map set status = 'INACTIVE', updated_at = now(), updated_by = v_actor where id = v_old.id;
  end if;
  insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, statutory_code, deduction_type, account_id, note, created_by, updated_by)
  values (v_org, p_legal_entity_id, v_role, v_stat, v_ded, v_acc, v_note, v_actor, v_actor) returning id into v_new;
  return jsonb_build_object('id', v_new, 'unchanged', false, 'replaced_id', v_old.id);
end
$f$;

-- ─────────────────────────── readiness (READ) ───────────────────────────
create function mfin.fn_mfin_payroll_account_map_readiness(p_legal_entity_id uuid) returns jsonb
language plpgsql stable security definer set search_path = mfin, admin, wfo, pg_temp as $f$
declare v_org bigint; v_le mfin.legal_entity; v_missing text[] := '{}'; v_warn text[] := '{}'; r record; c record;
begin
  v_org := mfin.fn_mfin_read_org('MFIN_PAYROLL_SETUP');
  select * into v_le from mfin.legal_entity where id = p_legal_entity_id;
  if not found then raise exception 'That legal entity does not exist.' using errcode = 'P0002'; end if;
  if v_le.organization_id is distinct from v_org then raise exception 'That legal entity is not in your active organization.' using errcode = '42501'; end if;
  for r in select role_code, role_name from mfin.payroll_account_role where is_required order by display_order loop
    if not exists (select 1 from mfin.payroll_account_map m where m.legal_entity_id = p_legal_entity_id and m.role_code = r.role_code and m.status = 'ACTIVE') then
      v_missing := v_missing || ('No account is mapped for "' || r.role_name || '".');
    end if;
  end loop;
  -- Every statutory code in use (an active config row of this organization or the template, or an active authority of this organization for this entity or for all) needs a liability account.
  for c in
    select code from (
      select upper(btrim(k.statutory_code)) as code from wfo.wfo_payroll_component_config k
       where k.organization_id in (v_org, 0) and k.is_active is true and nullif(btrim(k.statutory_code), '') is not null
      union
      select upper(btrim(x)) from wfo.wfo_payroll_authority au, unnest(au.statutory_codes) as x
       where au.organization_id = v_org and au.status is true and (au.legal_entity_uuid is null or au.legal_entity_uuid = p_legal_entity_id) and nullif(btrim(x), '') is not null
    ) s order by code
  loop
    if not exists (select 1 from mfin.payroll_account_map m where m.legal_entity_id = p_legal_entity_id and m.role_code = 'STATUTORY_LIABILITY' and m.statutory_code = c.code and m.status = 'ACTIVE') then
      v_missing := v_missing || ('No liability account is mapped for statutory code ' || c.code || '.');
    end if;
  end loop;
  if not exists (select 1 from mfin.accounting_book b where b.legal_entity_id = p_legal_entity_id and b.book_type = 'PRIMARY' and b.status = 'ACTIVE') then
    v_missing := v_missing || 'This legal entity has no active PRIMARY accounting book, so nothing can be posted for it.'::text;
  end if;
  if not exists (select 1 from mfin.bank_account ba where ba.legal_entity_id = p_legal_entity_id and ba.gl_account_id is not null) then
    v_missing := v_missing || 'This legal entity has no bank account linked to a ledger account, so salary and statutory payments cannot be recorded.'::text;
  end if;
  -- Warnings: mapped accounts that ask for a tax code or a department (not enforced by any posting path today).
  for r in select a.account_code, a.account_name, a.tax_code_required, a.department_required
             from mfin.payroll_account_map m join mfin.account a on a.id = m.account_id
            where m.legal_entity_id = p_legal_entity_id and m.status = 'ACTIVE' and (a.tax_code_required or a.department_required) loop
    v_warn := v_warn || ('Account ' || r.account_code || ' ' || r.account_name || ' asks for ' ||
                         case when r.tax_code_required and r.department_required then 'a tax code and a department' when r.tax_code_required then 'a tax code' else 'a department' end || ' on every line; payroll lines carry none.');
  end loop;
  return jsonb_build_object('ready', coalesce(array_length(v_missing, 1), 0) = 0, 'missing', to_jsonb(v_missing), 'warnings', to_jsonb(v_warn));
end
$f$;

revoke all on function mfin.fn_mfin_payroll_account_map_list(uuid), mfin.fn_mfin_payroll_account_map_save(uuid, jsonb), mfin.fn_mfin_payroll_account_map_readiness(uuid) from public, anon;
grant execute on function mfin.fn_mfin_payroll_account_map_list(uuid), mfin.fn_mfin_payroll_account_map_save(uuid, jsonb), mfin.fn_mfin_payroll_account_map_readiness(uuid) to authenticated;

do $postcheck$
begin
  if has_function_privilege('anon', 'mfin.fn_mfin_payroll_account_map_list(uuid)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_payroll_account_map_save(uuid,jsonb)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_payroll_account_map_readiness(uuid)', 'execute') then
    raise exception 'PAY73_POSTCHECK: anon can execute a function. Rolling back.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_refusal(uuid,uuid,text)', 'execute')
     or has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_map_guard()', 'execute') then
    raise exception 'PAY73_POSTCHECK: an internal helper is executable by authenticated. Rolling back.';
  end if;
  if has_table_privilege('authenticated', 'mfin.payroll_account_role', 'select') or has_table_privilege('authenticated', 'mfin.payroll_account_map', 'select')
     or has_table_privilege('anon', 'mfin.payroll_account_role', 'select') or has_table_privilege('anon', 'mfin.payroll_account_map', 'select') then
    raise exception 'PAY73_POSTCHECK: a new table is readable by anon or authenticated. Rolling back.';
  end if;
  if (select count(*) from mfin.payroll_account_role) <> 7 then
    raise exception 'PAY73_POSTCHECK: the seven account roles were not seeded. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261119073000', 'payroll_account_mapping');

commit;

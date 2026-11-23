-- Druthion One -- Stage 1: row-level security for the MFIN master-data tables.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- Creates SELECT / INSERT / UPDATE / DELETE policies on eighteen master-data
-- tables, in the shape 20260911133000 established for `customer` and `vendor`:
--
--     using (fn_has_interface_privilege_in_org(<org>, array['<CODE>'], '<ACTION>'))
--
-- It creates NO table, NO column, NO grant beyond `authenticated`, and it never
-- touches the transaction or accounting tables -- those are Stage 2.
--
-- ============================================================================
-- ⚠️ EVERY OWNERSHIP PATH IN THIS FILE IS WRITTEN OUT. NOTHING IS DISCOVERED.
-- ============================================================================
-- An earlier draft of this migration read `information_schema.columns` and
-- `pg_constraint` at apply time and generated its policies with
-- `execute format(...)`. That draft is superseded and the approach is rejected.
--
-- The reason is not style. A discovered policy is a sentence the database wrote
-- about itself, and nobody reviews it before it becomes law: you cannot read
-- this file and know what `tax_rate` will allow, because the answer depends on
-- which foreign keys happen to exist on the day it runs. Add a column named
-- `organization_id` to a child table for an unrelated reason and the generated
-- policy silently changes meaning. Add a second foreign key and the generator
-- picks differently, or gives up, without anyone deciding.
--
-- So: every path below is declared as literal SQL. PART 5, PART 6 and PART 7
-- contain one `create policy` statement per table per action, with the join
-- written out. What you read is what the database enforces.
--
-- The catalog is still consulted in PART 2, but only to CHECK the declaration,
-- never to derive it. If a declared table or column is absent, or has a type
-- the declared join cannot use, the migration raises and writes nothing. It
-- refuses; it does not adapt.
--
-- ============================================================================
-- THE THREE OWNERSHIP SHAPES, AND WHICH TABLE IS IN WHICH
-- ============================================================================
--
-- ── DIRECT: the row carries `organization_id` itself. ───────────────────────
--   legal_entity           MFIN_ADM_ENTITY
--   organization_location  MFIN_ADM_LOCATION
--   payment_term           MFIN_ADM_PAYTERM
--   accounting_book        MFIN_ADM_BOOK
--   chart_of_accounts      MFIN_ADM_COA
--   fiscal_calendar        MFIN_ADM_PERIOD
--   tax_regime             MFIN_ADM_TAX_REGIME
--   document_sequence      MFIN_ADM_SEQUENCE
--   project                MFIN_ADM_PROJECT
--   code_value             MFIN_ADM_CODELIST
--
-- ── INHERITED: the row's tenant lives on an ancestor. ───────────────────────
--   account             -> chart_of_accounts_id -> chart_of_accounts.organization_id
--                          MFIN_ADM_COA
--   fiscal_year         -> fiscal_calendar_id   -> fiscal_calendar.organization_id
--                          MFIN_ADM_PERIOD
--   accounting_period   -> fiscal_year_id -> fiscal_year.fiscal_calendar_id
--                                         -> fiscal_calendar.organization_id
--                          MFIN_ADM_PERIOD
--   tax_category        -> tax_regime_id -> tax_regime.organization_id
--                          MFIN_ADM_TAX_CAT
--   tax_jurisdiction    -> tax_regime_id -> tax_regime.organization_id
--                          MFIN_ADM_TAX_JURIS
--   tax_rate            -> TWO paths, both required. See below.
--                          MFIN_ADM_TAX_RATE
--
-- ── GLOBAL: shared reference data with no tenant at all. ────────────────────
--   currency    MFIN_ADM_CURRENCY   (that code gates the SCREEN, not the rows)
--   code_list   MFIN_ADM_CODELIST   (list definitions are global; the VALUES
--                                    in them are tenant data -- see code_value)
--   Read-only to signed-in users. PART 7 explains why they get no tenant
--   policy and no write grant at all.
--
-- ============================================================================
-- ⚠️ tax_rate HAS TWO OWNERS AND THEY MUST AGREE
-- ============================================================================
-- A tax_rate points at a tax_category AND a tax_jurisdiction. Each of those
-- reaches an organization through its own tax_regime. Those two organizations
-- are not guaranteed by the schema to be the same one.
--
-- Picking either path alone is a leak. Scope by the category's regime and a row
-- whose jurisdiction belongs to another tenant is exposed to this one; scope by
-- the jurisdiction's regime and the mirror image happens. Whichever you choose,
-- the other half of the row belongs to somebody else.
--
-- So neither is chosen. A tax_rate is visible only when BOTH paths resolve and
-- resolve to the SAME organization, and the caller holds MFIN_ADM_TAX_RATE in
-- that organization. A row whose two halves disagree resolves to NULL and is
-- visible to NOBODY -- not to either tenant, not to both. That is the correct
-- treatment of an inconsistent row: it is not this migration's job to decide
-- which of two tenants a malformed row belongs to, and exposing it to either
-- would be that decision made silently.
--
-- The identical predicate governs INSERT and UPDATE, so a mismatched pair
-- cannot be created or assembled by editing an existing row.
--
-- ============================================================================
-- ⚠️ WHY THE INHERITED PATHS RUN THROUGH `security definer` FUNCTIONS
-- ============================================================================
-- A subquery inside a policy is evaluated as the CALLING user, so the parent
-- table's own RLS applies to it. Written naively, `tax_category`'s policy would
-- join `tax_regime` -- and a user holding MFIN_ADM_TAX_CAT but not
-- MFIN_ADM_TAX_REGIME would see zero tax categories, because the parent rows
-- they need to prove ownership are hidden from them. The screen would render
-- empty and the grant would look broken.
--
-- PART 3 therefore puts each declared join inside a tiny `security definer`
-- function that takes a key and returns ONE bigint: the owning organization_id.
-- The join is bypassed-RLS; nothing else is. No row data crosses the boundary,
-- only the tenant number that the policy is about to test the caller against.
-- These functions are the "explicit EXISTS join", lifted out of the policy text
-- so that a child's visibility depends on the child's grant and nothing else.
--
-- ⚠️ They return NULL when the path does not resolve, and
--    fn_has_interface_privilege_in_org(NULL, ...) is FALSE -- an orphan row,
--    a NULL foreign key and a mismatched tax_rate all fail closed.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   · No generic foreign-key discovery.
--   · No dynamically generated policy.
--   · No `using (true)` on anything holding tenant data.
--   · No "any authenticated user" policy over tenant rows.
--   · No RLS disabled, anywhere, for any reason.
--   · No service_role grant.
--   · No guessed organization path -- a path it cannot verify, it refuses.
--   · No change to `customer` or `vendor`, whose policies belong to
--     20260911133000. PART 9 asserts they are untouched.
--   · No policy on a Stage 2 table: ar_invoice, ar_invoice_line, ap_invoice,
--     ap_invoice_line, payment, payment_allocation, receipt, receipt_allocation,
--     journal_entry, journal_entry_line, posting_batch, documents.
--
-- Schema: mfin. Idempotent. Reversible:
--   supabase/rollbacks/20260913100000_mfin_master_data_rls_rollback.sql
-- Verified by:
--   supabase/tests/mfin_master_data_rls_test.sql (against the fixture beside it)
--
-- NOT APPLIED to any project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- Preflight: the things every policy below depends on.
--
-- ⚠️ These raise. A policy created against a missing privilege function would
--    not fail loudly -- it would be created successfully and then evaluate to an
--    error on every query, locking the table instead of scoping it.
-- ============================================================================
do $$
declare
  v_count int;
  v_missing text;
begin
  select count(*) into v_count
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_has_interface_privilege_in_org';
  if v_count = 0 then
    raise exception 'admin.fn_has_interface_privilege_in_org() does not exist. Every policy in this migration calls it; creating them without it would lock every table listed rather than secure it. Nothing was changed.';
  end if;

  -- The interface codes must be registered under MFIN, or a perfectly correct
  -- policy points at a privilege nobody can hold and the screen is empty forever.
  select string_agg(wanted.code, ', ' order by wanted.code) into v_missing
  from (values
    ('MFIN_ADM_ENTITY'), ('MFIN_ADM_LOCATION'), ('MFIN_ADM_PAYTERM'),
    ('MFIN_ADM_BOOK'), ('MFIN_ADM_COA'), ('MFIN_ADM_PERIOD'),
    ('MFIN_ADM_TAX_REGIME'), ('MFIN_ADM_TAX_JURIS'), ('MFIN_ADM_TAX_CAT'),
    ('MFIN_ADM_TAX_RATE'), ('MFIN_ADM_CURRENCY'), ('MFIN_ADM_CODELIST'),
    ('MFIN_ADM_SEQUENCE'), ('MFIN_ADM_PROJECT')
  ) as wanted(code)
  where not exists (
    select 1
    from admin.application_interface ai
    join admin.application app on app.application_id = ai.application_id
    where app.application_code = 'MFIN' and ai.interface_code = wanted.code
  );
  if v_missing is not null then
    raise exception 'These interface codes are not registered under MFIN: %. Apply 20260912100000_register_full_mfin_navigation.sql first. Nothing was changed.', v_missing;
  end if;

  raise notice 'Preflight passed: privilege function present, all 14 interface codes registered under MFIN.';
end $$;

-- ============================================================================
-- PART 2 -- Verify the declared shape. CHECKING, not deriving.
--
-- ⚠️ Read the difference carefully, because it is the whole point of the
--    rewrite. This block does not ask the catalog "where does tenancy live?".
--    It states where tenancy lives -- every column named below is written in
--    this file -- and asks the catalog only "is that true?". If the answer is
--    no, the migration aborts with the offending column named. It never
--    substitutes a different path.
-- ============================================================================
do $$
declare
  r record;
  v_type text;
  v_problems text[] := array[]::text[];
begin
  -- Every table this migration will write a policy on must exist.
  for r in
    select t from unnest(array[
      'legal_entity', 'organization_location', 'payment_term', 'accounting_book',
      'chart_of_accounts', 'fiscal_calendar', 'tax_regime', 'document_sequence',
      'project', 'code_value',
      'account', 'fiscal_year', 'accounting_period', 'tax_category',
      'tax_jurisdiction', 'tax_rate',
      'currency', 'code_list'
    ]) as t
  loop
    if to_regclass(format('mfin.%I', r.t)) is null then
      v_problems := v_problems || format('table mfin.%s does not exist', r.t);
    end if;
  end loop;

  if array_length(v_problems, 1) > 0 then
    raise exception 'Declared tables missing: %. Nothing was changed.', array_to_string(v_problems, '; ');
  end if;

  -- Every DIRECT table must actually carry organization_id, and it must be the
  -- bigint the privilege function takes.
  for r in
    select t from unnest(array[
      'legal_entity', 'organization_location', 'payment_term', 'accounting_book',
      'chart_of_accounts', 'fiscal_calendar', 'tax_regime', 'document_sequence',
      'project', 'code_value'
    ]) as t
  loop
    select data_type into v_type from information_schema.columns
    where table_schema = 'mfin' and table_name = r.t and column_name = 'organization_id';
    if v_type is null then
      v_problems := v_problems || format('%s.organization_id missing (declared DIRECT)', r.t);
    elsif v_type <> 'bigint' then
      v_problems := v_problems || format('%s.organization_id is %s, expected bigint', r.t, v_type);
    end if;
  end loop;

  -- Every declared inheritance step must exist: the child's foreign-key column,
  -- and the ancestor column it lands on.
  for r in
    select * from (values
      ('account',           'chart_of_accounts_id'),
      ('fiscal_year',       'fiscal_calendar_id'),
      ('accounting_period', 'fiscal_year_id'),
      ('tax_category',      'tax_regime_id'),
      ('tax_jurisdiction',  'tax_regime_id'),
      ('tax_rate',          'tax_category_id'),
      ('tax_rate',          'tax_jurisdiction_id'),
      -- the intermediate hop accounting_period reaches through
      ('fiscal_year',       'fiscal_calendar_id'),
      ('chart_of_accounts', 'id'),
      ('fiscal_calendar',   'id'),
      ('fiscal_year',       'id'),
      ('tax_regime',        'id'),
      ('tax_category',      'id'),
      ('tax_jurisdiction',  'id')
    ) as v(tbl, col)
  loop
    if not exists (
      select 1 from information_schema.columns
      where table_schema = 'mfin' and table_name = r.tbl and column_name = r.col
    ) then
      v_problems := v_problems || format('%s.%s missing (a declared ownership path reads it)', r.tbl, r.col);
    end if;
  end loop;

  -- The two GLOBAL tables must NOT be tenant-scoped. If one of them grows an
  -- organization_id, the read-only policy PART 7 writes is the wrong shape for
  -- it and somebody must decide deliberately -- so this refuses rather than
  -- quietly leaving global reads open over tenant rows.
  for r in select t from unnest(array['currency', 'code_list']) as t loop
    if exists (
      select 1 from information_schema.columns
      where table_schema = 'mfin' and table_name = r.t and column_name = 'organization_id'
    ) then
      v_problems := v_problems || format('%s now has organization_id but is declared GLOBAL; its read-only-to-all-users policy would expose tenant rows. Reclassify it deliberately', r.t);
    end if;
  end loop;

  if array_length(v_problems, 1) > 0 then
    raise exception 'The declared ownership map does not match this database: %. Nothing was changed. Correct the declaration in this file -- do not let the migration pick a different path.', array_to_string(v_problems, '; ');
  end if;

  raise notice 'Shape check passed: 10 DIRECT tables carry organization_id, 6 inheritance paths resolve, 2 global tables are tenant-free.';
end $$;

-- ============================================================================
-- PART 3 -- The inherited ownership paths, written out once each.
--
-- ⚠️ Each function is the literal join from the map at the top of this file.
--    They are `stable` (same answer within a statement, so the planner may cache
--    them) and `security definer` (so a child's visibility does not silently
--    depend on the caller also holding the PARENT screen's grant -- see the
--    header). `set search_path` is not optional on a definer function: without
--    it, a caller could point these at tables of their own.
--
-- ⚠️ Each returns a single bigint and nothing else. The only fact that crosses
--    the definer boundary is which organization owns the row -- which the policy
--    is about to test the caller against anyway.
-- ============================================================================

-- account.chart_of_accounts_id -> chart_of_accounts.organization_id
create or replace function mfin.fn_mfin_org_of_chart_of_accounts(p_chart_of_accounts_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select coa.organization_id
  from mfin.chart_of_accounts coa
  where coa.id = p_chart_of_accounts_id;
$$;

-- fiscal_year.fiscal_calendar_id -> fiscal_calendar.organization_id
create or replace function mfin.fn_mfin_org_of_fiscal_calendar(p_fiscal_calendar_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select fc.organization_id
  from mfin.fiscal_calendar fc
  where fc.id = p_fiscal_calendar_id;
$$;

-- accounting_period.fiscal_year_id -> fiscal_year.fiscal_calendar_id
--                                  -> fiscal_calendar.organization_id
-- ⚠️ Two hops, both written out. accounting_period does NOT reach an
--    organization in one step and must not be given a one-step policy.
create or replace function mfin.fn_mfin_org_of_fiscal_year(p_fiscal_year_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select fc.organization_id
  from mfin.fiscal_year fy
  join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
  where fy.id = p_fiscal_year_id;
$$;

-- tax_category.tax_regime_id     -> tax_regime.organization_id
-- tax_jurisdiction.tax_regime_id -> tax_regime.organization_id
create or replace function mfin.fn_mfin_org_of_tax_regime(p_tax_regime_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select tr.organization_id
  from mfin.tax_regime tr
  where tr.id = p_tax_regime_id;
$$;

-- ⚠️ tax_rate: BOTH paths, and they must agree. See the header for why neither
--    one alone is acceptable.
--
--    category path:     tax_category_id     -> tax_category.tax_regime_id
--                                           -> tax_regime.organization_id
--    jurisdiction path: tax_jurisdiction_id -> tax_jurisdiction.tax_regime_id
--                                           -> tax_regime.organization_id
--
--    The `where` clause requires both joins to produce a row AND the two
--    organizations to be equal. Any other outcome -- a null key, an orphan, or
--    two different tenants -- yields no row, so the function returns NULL and
--    the calling policy evaluates to false. An inconsistent tax_rate is
--    therefore invisible to BOTH tenants rather than visible to either.
create or replace function mfin.fn_mfin_org_of_tax_rate(
  p_tax_category_id uuid,
  p_tax_jurisdiction_id uuid)
returns bigint
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select category_regime.organization_id
  from mfin.tax_category tc
  join mfin.tax_regime category_regime
    on category_regime.id = tc.tax_regime_id
  join mfin.tax_jurisdiction tj
    on tj.id = p_tax_jurisdiction_id
  join mfin.tax_regime jurisdiction_regime
    on jurisdiction_regime.id = tj.tax_regime_id
  where tc.id = p_tax_category_id
    and category_regime.organization_id = jurisdiction_regime.organization_id;
$$;

-- ⚠️ The GLOBAL predicate. `currency` and `code_list` have no tenant, so there
--    is no organization to test the caller in -- and fabricating one would be
--    the guess this rewrite exists to remove.
--
--    What replaces it is the weakest honest statement: the caller is a
--    provisioned, active Druthion user. Not `true`. A disabled or removed
--    app_user stops reading the ISO currency list at the same moment they stop
--    being a user, which `true` would not give.
create or replace function mfin.fn_mfin_is_active_app_user()
returns boolean
language sql
stable
security definer
set search_path = mfin, pg_temp
as $$
  select exists (
    select 1 from admin.app_user au
    where au.auth_user_id = auth.uid()
      and au.status = true
  );
$$;

revoke all on function mfin.fn_mfin_org_of_chart_of_accounts(uuid) from public;
revoke all on function mfin.fn_mfin_org_of_fiscal_calendar(uuid) from public;
revoke all on function mfin.fn_mfin_org_of_fiscal_year(uuid) from public;
revoke all on function mfin.fn_mfin_org_of_tax_regime(uuid) from public;
revoke all on function mfin.fn_mfin_org_of_tax_rate(uuid, uuid) from public;
revoke all on function mfin.fn_mfin_is_active_app_user() from public;

grant execute on function mfin.fn_mfin_org_of_chart_of_accounts(uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_fiscal_calendar(uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_fiscal_year(uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_tax_regime(uuid) to authenticated;
grant execute on function mfin.fn_mfin_org_of_tax_rate(uuid, uuid) to authenticated;
grant execute on function mfin.fn_mfin_is_active_app_user() to authenticated;

-- ============================================================================
-- PART 4 -- Grants and RLS.
--
-- ⚠️ Both are necessary and they do different jobs. RLS narrows what rows a
--    role may see; it does not give the role access to the table in the first
--    place. A policy without the grant is `permission denied`.
--
-- ⚠️ `enable row level security` on a table that already has it is a no-op. The
--    live audit shows RLS already on for all eighteen; these statements are here
--    so the file is correct on a database where one was turned off, not because
--    anything is being changed.
-- ============================================================================
grant select, insert, update, delete on mfin.legal_entity          to authenticated;
grant select, insert, update, delete on admin.organization_location to authenticated;
grant select, insert, update, delete on mfin.payment_term          to authenticated;
grant select, insert, update, delete on mfin.accounting_book       to authenticated;
grant select, insert, update, delete on mfin.chart_of_accounts     to authenticated;
grant select, insert, update, delete on mfin.fiscal_calendar       to authenticated;
grant select, insert, update, delete on mfin.tax_regime            to authenticated;
grant select, insert, update, delete on mfin.document_sequence     to authenticated;
grant select, insert, update, delete on mfin.project               to authenticated;
grant select, insert, update, delete on admin.code_value            to authenticated;
grant select, insert, update, delete on mfin.account               to authenticated;
grant select, insert, update, delete on mfin.fiscal_year           to authenticated;
grant select, insert, update, delete on mfin.accounting_period     to authenticated;
grant select, insert, update, delete on mfin.tax_category          to authenticated;
grant select, insert, update, delete on mfin.tax_jurisdiction      to authenticated;
grant select, insert, update, delete on mfin.tax_rate              to authenticated;

-- ⚠️ The two global tables get SELECT and nothing else, and the revoke is
--    explicit rather than assumed. A write refused by a missing GRANT raises
--    `permission denied` -- a hard, distinguishable error the frontend can
--    report honestly -- whereas a write refused by a missing POLICY is a silent
--    zero-row result that looks like the write succeeded against nothing.
grant  select                        on mfin.currency  to authenticated;
revoke insert, update, delete        on mfin.currency  from authenticated;
grant  select                        on admin.code_list to authenticated;
revoke insert, update, delete        on admin.code_list from authenticated;

alter table mfin.legal_entity          enable row level security;
alter table admin.organization_location enable row level security;
alter table mfin.payment_term          enable row level security;
alter table mfin.accounting_book       enable row level security;
alter table mfin.chart_of_accounts     enable row level security;
alter table mfin.fiscal_calendar       enable row level security;
alter table mfin.tax_regime            enable row level security;
alter table mfin.document_sequence     enable row level security;
alter table mfin.project               enable row level security;
alter table admin.code_value            enable row level security;
alter table mfin.account               enable row level security;
alter table mfin.fiscal_year           enable row level security;
alter table mfin.accounting_period     enable row level security;
alter table mfin.tax_category          enable row level security;
alter table mfin.tax_jurisdiction      enable row level security;
alter table mfin.tax_rate              enable row level security;
alter table mfin.currency              enable row level security;
alter table admin.code_list             enable row level security;

-- ============================================================================
-- PART 5 -- DIRECT tables: the row carries its own organization_id.
--
-- ⚠️ UPDATE carries BOTH clauses, written out. The column reference means the
--    OLD row in USING and the NEW row in WITH CHECK, so the pair says "you may
--    edit rows you own, into a state you would still own" -- without the
--    write-side test a user could set organization_id to a tenant they have no
--    rights in and walk their own row out of their tenant.
--
--    ⚠️ To be accurate about WHY it is spelled out, because the usual folklore
--       is wrong: Postgres does NOT leave the write side unchecked when WITH
--       CHECK is omitted. It falls back to the USING expression, so a
--       USING-only UPDATE policy already refuses the relocation. This was
--       measured, not assumed -- an earlier draft of this file asserted the
--       opposite and the counterfactual disproved it.
--
--       The clause is still written out for a different and real reason: what
--       actually opens the escape is a DIFFERENT write-side expression, and
--       `with check (true)` is the easy mistake. An implicit rule cannot be
--       reviewed, and cannot be seen to have been weakened. Stating both
--       clauses makes the write-side rule visible at the call site, and PART 9
--       fails the migration if any of them is unconditional.
--
-- ⚠️ Policy names follow 20260911133000's `mfin_<table>_<action>`, which is what
--    lets the rollback find exactly what this file made and nothing else.
-- ============================================================================

-- ── legal_entity → MFIN_ADM_ENTITY ─────────────────────────────────────────
drop policy if exists mfin_legal_entity_select on mfin.legal_entity;
create policy mfin_legal_entity_select on mfin.legal_entity
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_ENTITY'], 'READ'));

drop policy if exists mfin_legal_entity_insert on mfin.legal_entity;
create policy mfin_legal_entity_insert on mfin.legal_entity
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_ENTITY'], 'CREATE'));

drop policy if exists mfin_legal_entity_update on mfin.legal_entity;
create policy mfin_legal_entity_update on mfin.legal_entity
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_ENTITY'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_ENTITY'], 'UPDATE'));

drop policy if exists mfin_legal_entity_delete on mfin.legal_entity;
create policy mfin_legal_entity_delete on mfin.legal_entity
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_ENTITY'], 'DELETE'));

-- ── organization_location → MFIN_ADM_LOCATION ──────────────────────────────
drop policy if exists mfin_organization_location_select on admin.organization_location;
create policy mfin_organization_location_select on admin.organization_location
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'READ'));

drop policy if exists mfin_organization_location_insert on admin.organization_location;
create policy mfin_organization_location_insert on admin.organization_location
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'CREATE'));

drop policy if exists mfin_organization_location_update on admin.organization_location;
create policy mfin_organization_location_update on admin.organization_location
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'UPDATE'));

drop policy if exists mfin_organization_location_delete on admin.organization_location;
create policy mfin_organization_location_delete on admin.organization_location
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_LOCATION'], 'DELETE'));

-- ── payment_term → MFIN_ADM_PAYTERM ────────────────────────────────────────
drop policy if exists mfin_payment_term_select on mfin.payment_term;
create policy mfin_payment_term_select on mfin.payment_term
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PAYTERM'], 'READ'));

drop policy if exists mfin_payment_term_insert on mfin.payment_term;
create policy mfin_payment_term_insert on mfin.payment_term
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PAYTERM'], 'CREATE'));

drop policy if exists mfin_payment_term_update on mfin.payment_term;
create policy mfin_payment_term_update on mfin.payment_term
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PAYTERM'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PAYTERM'], 'UPDATE'));

drop policy if exists mfin_payment_term_delete on mfin.payment_term;
create policy mfin_payment_term_delete on mfin.payment_term
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PAYTERM'], 'DELETE'));

-- ── accounting_book → MFIN_ADM_BOOK ────────────────────────────────────────
drop policy if exists mfin_accounting_book_select on mfin.accounting_book;
create policy mfin_accounting_book_select on mfin.accounting_book
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_BOOK'], 'READ'));

drop policy if exists mfin_accounting_book_insert on mfin.accounting_book;
create policy mfin_accounting_book_insert on mfin.accounting_book
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_BOOK'], 'CREATE'));

drop policy if exists mfin_accounting_book_update on mfin.accounting_book;
create policy mfin_accounting_book_update on mfin.accounting_book
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_BOOK'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_BOOK'], 'UPDATE'));

drop policy if exists mfin_accounting_book_delete on mfin.accounting_book;
create policy mfin_accounting_book_delete on mfin.accounting_book
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_BOOK'], 'DELETE'));

-- ── chart_of_accounts → MFIN_ADM_COA ───────────────────────────────────────
-- ⚠️ The SAME code as `account` below, deliberately. The chart is the header of
--    the accounts screen; a separate privilege for it would be one nobody grants
--    and a Chart of Accounts page that can never load its own header.
drop policy if exists mfin_chart_of_accounts_select on mfin.chart_of_accounts;
create policy mfin_chart_of_accounts_select on mfin.chart_of_accounts
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_COA'], 'READ'));

drop policy if exists mfin_chart_of_accounts_insert on mfin.chart_of_accounts;
create policy mfin_chart_of_accounts_insert on mfin.chart_of_accounts
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_COA'], 'CREATE'));

drop policy if exists mfin_chart_of_accounts_update on mfin.chart_of_accounts;
create policy mfin_chart_of_accounts_update on mfin.chart_of_accounts
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_COA'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_COA'], 'UPDATE'));

drop policy if exists mfin_chart_of_accounts_delete on mfin.chart_of_accounts;
create policy mfin_chart_of_accounts_delete on mfin.chart_of_accounts
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_COA'], 'DELETE'));

-- ── fiscal_calendar → MFIN_ADM_PERIOD ──────────────────────────────────────
drop policy if exists mfin_fiscal_calendar_select on mfin.fiscal_calendar;
create policy mfin_fiscal_calendar_select on mfin.fiscal_calendar
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PERIOD'], 'READ'));

drop policy if exists mfin_fiscal_calendar_insert on mfin.fiscal_calendar;
create policy mfin_fiscal_calendar_insert on mfin.fiscal_calendar
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PERIOD'], 'CREATE'));

drop policy if exists mfin_fiscal_calendar_update on mfin.fiscal_calendar;
create policy mfin_fiscal_calendar_update on mfin.fiscal_calendar
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PERIOD'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PERIOD'], 'UPDATE'));

drop policy if exists mfin_fiscal_calendar_delete on mfin.fiscal_calendar;
create policy mfin_fiscal_calendar_delete on mfin.fiscal_calendar
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PERIOD'], 'DELETE'));

-- ── tax_regime → MFIN_ADM_TAX_REGIME ───────────────────────────────────────
drop policy if exists mfin_tax_regime_select on mfin.tax_regime;
create policy mfin_tax_regime_select on mfin.tax_regime
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_TAX_REGIME'], 'READ'));

drop policy if exists mfin_tax_regime_insert on mfin.tax_regime;
create policy mfin_tax_regime_insert on mfin.tax_regime
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_TAX_REGIME'], 'CREATE'));

drop policy if exists mfin_tax_regime_update on mfin.tax_regime;
create policy mfin_tax_regime_update on mfin.tax_regime
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_TAX_REGIME'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_TAX_REGIME'], 'UPDATE'));

drop policy if exists mfin_tax_regime_delete on mfin.tax_regime;
create policy mfin_tax_regime_delete on mfin.tax_regime
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_TAX_REGIME'], 'DELETE'));

-- ── document_sequence → MFIN_ADM_SEQUENCE ──────────────────────────────────
drop policy if exists mfin_document_sequence_select on mfin.document_sequence;
create policy mfin_document_sequence_select on mfin.document_sequence
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_SEQUENCE'], 'READ'));

drop policy if exists mfin_document_sequence_insert on mfin.document_sequence;
create policy mfin_document_sequence_insert on mfin.document_sequence
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_SEQUENCE'], 'CREATE'));

drop policy if exists mfin_document_sequence_update on mfin.document_sequence;
create policy mfin_document_sequence_update on mfin.document_sequence
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_SEQUENCE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_SEQUENCE'], 'UPDATE'));

drop policy if exists mfin_document_sequence_delete on mfin.document_sequence;
create policy mfin_document_sequence_delete on mfin.document_sequence
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_SEQUENCE'], 'DELETE'));

-- ── project → MFIN_ADM_PROJECT ─────────────────────────────────────────────
drop policy if exists mfin_project_select on mfin.project;
create policy mfin_project_select on mfin.project
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PROJECT'], 'READ'));

drop policy if exists mfin_project_insert on mfin.project;
create policy mfin_project_insert on mfin.project
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PROJECT'], 'CREATE'));

drop policy if exists mfin_project_update on mfin.project;
create policy mfin_project_update on mfin.project
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PROJECT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PROJECT'], 'UPDATE'));

drop policy if exists mfin_project_delete on mfin.project;
create policy mfin_project_delete on mfin.project
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_PROJECT'], 'DELETE'));

-- ── code_value → MFIN_ADM_CODELIST ─────────────────────────────────────────
-- ⚠️ code_value is DIRECT: it carries organization_id itself. It is NOT scoped
--    through code_list, which is global -- the list DEFINITION is shared and the
--    VALUES in it are each tenant's own. Scoping the values through their list
--    would make every tenant's values visible to every other tenant, because
--    they all share the same list row.
drop policy if exists mfin_code_value_select on admin.code_value;
create policy mfin_code_value_select on admin.code_value
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_CODELIST'], 'READ'));

drop policy if exists mfin_code_value_insert on admin.code_value;
create policy mfin_code_value_insert on admin.code_value
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_CODELIST'], 'CREATE'));

drop policy if exists mfin_code_value_update on admin.code_value;
create policy mfin_code_value_update on admin.code_value
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_CODELIST'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_CODELIST'], 'UPDATE'));

drop policy if exists mfin_code_value_delete on admin.code_value;
create policy mfin_code_value_delete on admin.code_value
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_ADM_CODELIST'], 'DELETE'));

-- ============================================================================
-- PART 6 -- INHERITED tables: the tenant lives on an ancestor.
--
-- ⚠️ The same USING/WITH CHECK pairing as PART 5, and the write side matters
--    more here. On an inherited table the column that decides ownership is the
--    FOREIGN KEY, so the attack is REPARENTING: the user touches no
--    organization_id at all, they re-point a row they own at a parent in the
--    other tenant. The write-side expression runs the resolver against the NEW
--    key, which is what refuses it. (As in PART 5, Postgres would apply USING to
--    the new row anyway; the clause is written out so the rule is reviewable.)
-- ============================================================================

-- ── account → chart_of_accounts.organization_id → MFIN_ADM_COA ─────────────
drop policy if exists mfin_account_select on mfin.account;
create policy mfin_account_select on mfin.account
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
           array['MFIN_ADM_COA'], 'READ'));

drop policy if exists mfin_account_insert on mfin.account;
create policy mfin_account_insert on mfin.account
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
                array['MFIN_ADM_COA'], 'CREATE'));

drop policy if exists mfin_account_update on mfin.account;
create policy mfin_account_update on mfin.account
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
                array['MFIN_ADM_COA'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
                array['MFIN_ADM_COA'], 'UPDATE'));

drop policy if exists mfin_account_delete on mfin.account;
create policy mfin_account_delete on mfin.account
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_chart_of_accounts(chart_of_accounts_id),
           array['MFIN_ADM_COA'], 'DELETE'));

-- ── fiscal_year → fiscal_calendar.organization_id → MFIN_ADM_PERIOD ────────
drop policy if exists mfin_fiscal_year_select on mfin.fiscal_year;
create policy mfin_fiscal_year_select on mfin.fiscal_year
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id),
           array['MFIN_ADM_PERIOD'], 'READ'));

drop policy if exists mfin_fiscal_year_insert on mfin.fiscal_year;
create policy mfin_fiscal_year_insert on mfin.fiscal_year
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id),
                array['MFIN_ADM_PERIOD'], 'CREATE'));

drop policy if exists mfin_fiscal_year_update on mfin.fiscal_year;
create policy mfin_fiscal_year_update on mfin.fiscal_year
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id),
                array['MFIN_ADM_PERIOD'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id),
                array['MFIN_ADM_PERIOD'], 'UPDATE'));

drop policy if exists mfin_fiscal_year_delete on mfin.fiscal_year;
create policy mfin_fiscal_year_delete on mfin.fiscal_year
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_fiscal_calendar(fiscal_calendar_id),
           array['MFIN_ADM_PERIOD'], 'DELETE'));

-- ── accounting_period → fiscal_year → fiscal_calendar → MFIN_ADM_PERIOD ────
-- ⚠️ Two hops. The resolver walks both; this table has no one-step path to an
--    organization and must not be given one.
drop policy if exists mfin_accounting_period_select on mfin.accounting_period;
create policy mfin_accounting_period_select on mfin.accounting_period
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id),
           array['MFIN_ADM_PERIOD'], 'READ'));

drop policy if exists mfin_accounting_period_insert on mfin.accounting_period;
create policy mfin_accounting_period_insert on mfin.accounting_period
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id),
                array['MFIN_ADM_PERIOD'], 'CREATE'));

drop policy if exists mfin_accounting_period_update on mfin.accounting_period;
create policy mfin_accounting_period_update on mfin.accounting_period
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id),
                array['MFIN_ADM_PERIOD'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id),
                array['MFIN_ADM_PERIOD'], 'UPDATE'));

drop policy if exists mfin_accounting_period_delete on mfin.accounting_period;
create policy mfin_accounting_period_delete on mfin.accounting_period
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_fiscal_year(fiscal_year_id),
           array['MFIN_ADM_PERIOD'], 'DELETE'));

-- ── tax_category → tax_regime.organization_id → MFIN_ADM_TAX_CAT ───────────
drop policy if exists mfin_tax_category_select on mfin.tax_category;
create policy mfin_tax_category_select on mfin.tax_category
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
           array['MFIN_ADM_TAX_CAT'], 'READ'));

drop policy if exists mfin_tax_category_insert on mfin.tax_category;
create policy mfin_tax_category_insert on mfin.tax_category
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
                array['MFIN_ADM_TAX_CAT'], 'CREATE'));

drop policy if exists mfin_tax_category_update on mfin.tax_category;
create policy mfin_tax_category_update on mfin.tax_category
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
                array['MFIN_ADM_TAX_CAT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
                array['MFIN_ADM_TAX_CAT'], 'UPDATE'));

drop policy if exists mfin_tax_category_delete on mfin.tax_category;
create policy mfin_tax_category_delete on mfin.tax_category
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
           array['MFIN_ADM_TAX_CAT'], 'DELETE'));

-- ── tax_jurisdiction → tax_regime.organization_id → MFIN_ADM_TAX_JURIS ─────
drop policy if exists mfin_tax_jurisdiction_select on mfin.tax_jurisdiction;
create policy mfin_tax_jurisdiction_select on mfin.tax_jurisdiction
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
           array['MFIN_ADM_TAX_JURIS'], 'READ'));

drop policy if exists mfin_tax_jurisdiction_insert on mfin.tax_jurisdiction;
create policy mfin_tax_jurisdiction_insert on mfin.tax_jurisdiction
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
                array['MFIN_ADM_TAX_JURIS'], 'CREATE'));

drop policy if exists mfin_tax_jurisdiction_update on mfin.tax_jurisdiction;
create policy mfin_tax_jurisdiction_update on mfin.tax_jurisdiction
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
                array['MFIN_ADM_TAX_JURIS'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
                array['MFIN_ADM_TAX_JURIS'], 'UPDATE'));

drop policy if exists mfin_tax_jurisdiction_delete on mfin.tax_jurisdiction;
create policy mfin_tax_jurisdiction_delete on mfin.tax_jurisdiction
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_tax_regime(tax_regime_id),
           array['MFIN_ADM_TAX_JURIS'], 'DELETE'));

-- ── tax_rate → BOTH regimes, which must agree → MFIN_ADM_TAX_RATE ──────────
-- ⚠️ fn_mfin_org_of_tax_rate returns the organization ONLY when the category's
--    regime and the jurisdiction's regime resolve to the same one. Otherwise it
--    returns NULL, fn_has_interface_privilege_in_org(NULL, ...) is false, and
--    the row is invisible and unwritable for everyone. See the header.
drop policy if exists mfin_tax_rate_select on mfin.tax_rate;
create policy mfin_tax_rate_select on mfin.tax_rate
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id),
           array['MFIN_ADM_TAX_RATE'], 'READ'));

drop policy if exists mfin_tax_rate_insert on mfin.tax_rate;
create policy mfin_tax_rate_insert on mfin.tax_rate
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id),
                array['MFIN_ADM_TAX_RATE'], 'CREATE'));

drop policy if exists mfin_tax_rate_update on mfin.tax_rate;
create policy mfin_tax_rate_update on mfin.tax_rate
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id),
                array['MFIN_ADM_TAX_RATE'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id),
                array['MFIN_ADM_TAX_RATE'], 'UPDATE'));

drop policy if exists mfin_tax_rate_delete on mfin.tax_rate;
create policy mfin_tax_rate_delete on mfin.tax_rate
  for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_tax_rate(tax_category_id, tax_jurisdiction_id),
           array['MFIN_ADM_TAX_RATE'], 'DELETE'));

-- ============================================================================
-- PART 7 -- GLOBAL reference data: currency and code_list.
--
-- ⚠️ These rows belong to no tenant, so there is no organization_id to pass to
--    fn_has_interface_privilege_in_org -- and inventing one (the caller's own,
--    say) would be exactly the guess this rewrite removes. A tenant privilege
--    check over untenanted rows is not a stricter policy, it is a wrong one.
--
-- ⚠️ Nor is it `using (true)`. The predicate is the weakest statement that is
--    still true and still a statement: the caller is a provisioned, ACTIVE
--    Druthion user. Deactivate an app_user and their access to the ISO currency
--    list ends with everything else -- which `true` would not do.
--
-- ⚠️ MFIN_ADM_CURRENCY and MFIN_ADM_CODELIST still gate the SCREENS through the
--    navigation tree. They are UI authorization. They are deliberately NOT in
--    these policies, because a row-level privilege check needs an organization
--    and these rows do not have one.
--
-- ⚠️ NO write policy, and PART 4 revoked insert/update/delete. Two independent
--    refusals on purpose: even if someone later adds a write policy by hand, the
--    missing grant still refuses. Changing shared reference data is an operator
--    procedure (supabase/RUNBOOK.md), not something a browser session does.
-- ============================================================================
drop policy if exists mfin_currency_select on mfin.currency;
create policy mfin_currency_select on mfin.currency
  for select to authenticated
  using (mfin.fn_mfin_is_active_app_user());

drop policy if exists mfin_currency_insert on mfin.currency;
drop policy if exists mfin_currency_update on mfin.currency;
drop policy if exists mfin_currency_delete on mfin.currency;

drop policy if exists mfin_code_list_select on admin.code_list;
create policy mfin_code_list_select on admin.code_list
  for select to authenticated
  using (mfin.fn_mfin_is_active_app_user());

drop policy if exists mfin_code_list_insert on admin.code_list;
drop policy if exists mfin_code_list_update on admin.code_list;
drop policy if exists mfin_code_list_delete on admin.code_list;

-- ============================================================================
-- PART 8 -- Converge: remove policies from the superseded draft.
--
-- ⚠️ The rejected discovery-based draft named two tables this map does not:
--    `location` and `org_location`, both guesses at what is really
--    `organization_location`. If that draft was ever applied anywhere, its
--    policies are still sitting on those tables. Leaving them would mean the
--    database enforces something this file does not describe, which is the exact
--    failure the rewrite is meant to end.
--
--    `if exists` on a table that never existed is a no-op, so this is safe on a
--    database that only ever saw the final version.
-- ============================================================================
do $$
declare
  r record;
  v_dropped int := 0;
begin
  for r in
    select p.tablename, p.policyname
    from pg_policies p
    where p.schemaname = 'mfin'
      and p.tablename in ('location', 'org_location')
      and p.policyname in (
        'mfin_' || p.tablename || '_select',
        'mfin_' || p.tablename || '_insert',
        'mfin_' || p.tablename || '_update',
        'mfin_' || p.tablename || '_delete')
  loop
    execute format('drop policy if exists %I on mfin.%I', r.policyname, r.tablename);
    v_dropped := v_dropped + 1;
    raise notice 'CONVERGE  dropped superseded draft policy %.%', r.tablename, r.policyname;
  end loop;
  if v_dropped = 0 then
    raise notice 'CONVERGE  no superseded draft policies found (expected on a clean database).';
  end if;
end $$;

-- ============================================================================
-- PART 9 -- Assert what this migration must NOT have done, then report.
-- ============================================================================
do $$
declare
  v_count int;
  v_detail text;
begin
  -- customer and vendor belong to 20260911133000. Eight policies, untouched.
  select count(*) into v_count
  from pg_policies where schemaname = 'mfin' and tablename in ('customer', 'vendor');
  if v_count < 8 then
    raise exception 'customer/vendor hold only % policies; 20260911133000 created 8. This migration must not have changed them. Nothing has been committed.', v_count;
  end if;

  -- No policy this file wrote may be unconditional. Named here rather than
  -- trusted to review, and inside the transaction so a violation rolls back.
  select count(*), string_agg(tablename || '.' || policyname, ', ')
    into v_count, v_detail
  from pg_policies
  where schemaname = 'mfin'
    and policyname like 'mfin_%'
    and tablename not in ('customer', 'vendor')
    and (qual = 'true' or with_check = 'true');
  if v_count > 0 then
    raise exception 'FAIL: % policy/policies are unconditional: %. Nothing has been committed.', v_count, v_detail;
  end if;

  -- Stage 2 must still be untouched.
  select count(*), string_agg(distinct tablename, ', ')
    into v_count, v_detail
  from pg_policies
  where schemaname = 'mfin'
    and policyname like 'mfin_%'
    and tablename in (
      'ar_invoice', 'ar_invoice_line', 'ap_invoice', 'ap_invoice_line',
      'payment', 'payment_allocation', 'receipt', 'receipt_allocation',
      'journal_entry', 'journal_entry_line', 'posting_batch', 'documents');
  if v_count > 0 then
    raise exception 'FAIL: Stage 2 tables carry mfin_ policies (%). This migration does not create them. Nothing has been committed.', v_detail;
  end if;

  raise notice 'Assertions passed: customer/vendor intact, no unconditional policy, Stage 2 untouched.';
end $$;

do $$
declare
  r record;
  v_total int;
begin
  raise notice '--- MFIN master-data RLS, as committed ---';
  for r in
    select tablename,
           count(*) as policies,
           string_agg(cmd, '/' order by cmd) as actions
    from pg_policies
    where schemaname = 'mfin'
      and policyname like 'mfin_%'
      and tablename in (
        'legal_entity', 'organization_location', 'payment_term', 'accounting_book',
        'chart_of_accounts', 'fiscal_calendar', 'tax_regime', 'document_sequence',
        'project', 'code_value', 'account', 'fiscal_year', 'accounting_period',
        'tax_category', 'tax_jurisdiction', 'tax_rate', 'currency', 'code_list')
    group by tablename order by tablename
  loop
    raise notice '  % % [%]', rpad(r.tablename, 22), r.policies, r.actions;
  end loop;

  select count(*) into v_total
  from pg_policies
  where schemaname = 'mfin' and policyname like 'mfin_%'
    and tablename not in ('customer', 'vendor');
  raise notice '--- % policies over 18 tables: 10 direct, 6 inherited, 2 global read-only ---', v_total;
  raise notice 'Stage 2 (ar_invoice, ap_invoice, payment, receipt, journal_entry, posting_batch, their lines, documents) remains RLS-enabled with no policy, i.e. unreadable. The MFIN frontend keeps those screens on the not-connected gateway rather than rendering the refusal as an empty book.';
end $$;

commit;

notify pgrst, 'reload schema';

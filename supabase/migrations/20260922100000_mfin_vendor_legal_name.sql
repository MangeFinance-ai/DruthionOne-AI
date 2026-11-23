begin;

-- ============================================================================
-- 20260922100000_mfin_vendor_legal_name
--
-- Adds `mfin.vendor.legal_name text` (nullable).
--
-- ============================================================================
-- ⚠️ WHY A NEW COLUMN AND NOT A REUSED ONE
-- ============================================================================
--
-- A vendor has two names that are not the same thing, and the table held only
-- one of them:
--
--   `vendor_name`   the trading name a user recognises. Already on the table,
--                     already required, already the grid's primary column.
--   `legal_name`      the registered entity name that appears on the invoice,
--                     the contract and the tax filing. NOT on the table.
--
-- ⚠️ `legal_name` ALREADY EXISTS ON A DIFFERENT TABLE, AND THAT IS THE TRAP.
--    `mfin.legal_entity.legal_name` is the name of the ORGANIZATION'S
--    OWN entity — the one issuing the invoice. `PartyScreen` uses it today as
--    the label column of the Legal entity picker. Reusing it for the vendor's
--    registered name would mean two different businesses' names in one column.
--    Different table, different fact, different column.
--
-- ============================================================================
-- ⚠️ NULLABLE, DELIBERATELY
-- ============================================================================
--
-- Every vendor that already exists was created without one, and there is no
-- source to backfill from: the registered name is not derivable from the trading
-- name, and inventing it would put a false legal name on a real invoice. NOT
-- NULL would either refuse the migration or demand exactly that invention.
--
-- The form treats it as optional for the same reason. When finance decides it is
-- mandatory, that is a second migration over a table whose rows can by then be
-- backfilled deliberately — and the evidence for it will be a business decision,
-- not this file's guess.
--
-- ⚠️ IT DUPLICATES NEITHER `vendor_name` NOR `vendor_code`. Both keep their
--    columns, their form fields and their grid columns unchanged; PART 2 asserts
--    all three exist side by side afterwards.
--
-- Forward-only. Rollback:
--   supabase/rollbacks/20260922100000_mfin_vendor_legal_name_rollback.sql
-- ============================================================================

-- ============================================================================
-- PART 1 -- PREFLIGHT.
-- ============================================================================
do $$
declare v_type text;
begin
  if to_regclass('mfin.vendor') is null then
    raise exception
      'mfin.vendor is missing. This migration adds a column to a table it did not create '
      'and cannot proceed without it. Nothing was changed.';
  end if;

  -- ⚠️ IF THE COLUMN ALREADY EXISTS, ITS TYPE MUST BE THE ONE THE FRONTEND IS
  --    WRITTEN AGAINST. A pre-existing `legal_name` of another type would make
  --    the `add column if not exists` below a silent no-op, and the form would
  --    then write a string into whatever is really there.
  select data_type into v_type
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'vendor' and column_name = 'legal_name';

  if v_type is not null and v_type not in ('text', 'character varying') then
    raise exception
      'mfin.vendor.legal_name already exists as %, not text. Reconcile the contract before '
      'applying. Nothing was changed.', v_type;
  end if;

  if v_type is not null then
    raise notice 'vendor.legal_name already exists as %: this migration is a no-op.', v_type;
  end if;
end $$;

drop table if exists pg_temp.tmp_vendor_legal_name_before;
create temporary table pg_temp.tmp_vendor_legal_name_before as
select
  (select count(*) from mfin.vendor)                              as rows_before,
  (select count(*) from information_schema.columns
    where table_schema = 'mfin' and table_name = 'vendor')        as columns_before,
  (select count(*) from pg_policies
    where schemaname = 'mfin' and tablename = 'vendor')           as policies_before;

-- ============================================================================
-- PART 2 -- The change. One column.
-- ============================================================================
alter table mfin.vendor
  add column if not exists legal_name text;

comment on column mfin.vendor.legal_name is
  'The vendor''s registered legal entity name, as it should appear on an invoice, a contract or a '
  'tax filing. Distinct from vendor_name, which is the trading name, and from '
  'legal_entity.legal_name, which is the name of the ORGANISATION''S own entity rather than the '
  'vendor''s. Nullable: existing rows have no source to backfill from and a guessed legal name on a '
  'real invoice is worse than an absent one.';

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $$
declare
  b record;
  v_nullable text; v_type text; v_default text;
  v_rows bigint; v_columns bigint; v_policies bigint;
  v_missing text;
begin
  select * into b from pg_temp.tmp_vendor_legal_name_before;

  select is_nullable, data_type, column_default into v_nullable, v_type, v_default
  from information_schema.columns
  where table_schema = 'mfin' and table_name = 'vendor' and column_name = 'legal_name';

  if v_type is null then
    raise exception 'FAIL: vendor.legal_name does not exist after the ALTER.';
  end if;
  if v_nullable <> 'YES' then
    raise exception 'FAIL: vendor.legal_name is NOT NULL. Existing rows have nothing to backfill from.';
  end if;
  if v_default is not null then
    raise exception
      'FAIL: vendor.legal_name acquired a DEFAULT (%). A default here would write a legal name '
      'nobody chose onto every vendor.', v_default;
  end if;

  -- ⚠️ THE TWO COLUMNS THIS MUST NOT HAVE REPLACED. The requirement is "add
  --    Legal Name, keep Vendor Name and Vendor Code" and this is that
  --    sentence as an assertion.
  select string_agg(c.col, ', ') into v_missing
  from (values ('vendor_name'), ('vendor_code')) as c(col)
  where not exists (
    select 1 from information_schema.columns ic
    where ic.table_schema = 'mfin' and ic.table_name = 'vendor' and ic.column_name = c.col);
  if v_missing is not null then
    raise exception 'FAIL: % no longer exist(s) on vendor. This file adds a column; it replaces none.', v_missing;
  end if;

  -- Exactly one column appeared, no row changed, no policy moved.
  select count(*) into v_columns from information_schema.columns
   where table_schema = 'mfin' and table_name = 'vendor';
  select count(*) into v_rows from mfin.vendor;
  select count(*) into v_policies from pg_policies
   where schemaname = 'mfin' and tablename = 'vendor';

  if v_columns <> b.columns_before + 1 and v_columns <> b.columns_before then
    raise exception 'FAIL: the vendor column count moved by more than one (% -> %).', b.columns_before, v_columns;
  end if;
  if v_rows <> b.rows_before then
    raise exception 'FAIL: the vendor row count changed (% -> %). This file writes no row.', b.rows_before, v_rows;
  end if;
  if v_policies <> b.policies_before then
    raise exception 'FAIL: the vendor RLS policy count changed (% -> %).', b.policies_before, v_policies;
  end if;

  raise notice
    'Applied: vendor.legal_name added as nullable text with no default. vendor_name and '
    'vendor_code are untouched, % row(s) unchanged, % policy(ies) intact.', v_rows, v_policies;
end $$;

commit;

-- Druthion One -- ONE read-only audit of every remaining master-data contract.
--
-- ============================================================================
-- WHAT THIS IS FOR
-- ============================================================================
-- Four Administration screens have now failed live with the identical shape: a
-- form built from a SUBSET of its table, refused by PostgreSQL with 23502.
--
--     legal_entity   country_id, functional_currency_code, created_by, updated_by
--     payment_term   created_by, updated_by
--     fiscal_year    status_code (a column with no vocabulary -- migration 20260917100000)
--     project        legal_entity_id
--
-- Each was found by a user, one screen at a time. This file ends that: it reads
-- the complete contract of every table the Administration UI writes, in ONE
-- query, so the remaining mismatches are known before anybody meets them.
--
-- ============================================================================
-- HOW TO RUN IT
-- ============================================================================
-- Paste the whole file into the Supabase SQL Editor and run it as owner. It
-- returns a SINGLE result set, ordered, with one row per fact.
--
-- ⚠️ STRICTLY READ-ONLY. No INSERT, UPDATE, DELETE, ALTER, DROP, GRANT or
--    REVOKE; it creates no persistent object and writes no row. It is safe to
--    run against production.
--
-- ⚠️ NO psql BACKSLASH COMMANDS. `\set`, `\echo` and `\gset` return nothing in
--    the SQL Editor; everything here is plain SQL.
--
-- ⚠️ EVERY SECTION EMITS A ROW EVEN WHEN THE ANSWER IS ZERO. A GROUP BY over an
--    empty table emits NO row, which is indistinguishable from the row saying
--    "none" -- so the sections that could come back empty are driven from a
--    literal list instead.
--
-- Columns: ord | section | item | detail (jsonb)
--
-- ============================================================================
-- THE QUESTIONS THIS ANSWERS, AND WHAT EACH ONE UNBLOCKS
-- ============================================================================
--  1  Every NOT NULL column with no default, per table.
--        -> the complete list of remaining 23502s. §1 is the one to read first.
--  2  created_by / updated_by presence.
--        -> settles TABLES_WITHOUT_AUDIT_COLUMNS, which is empty and must stay
--           empty unless a table here proves otherwise.
--  3  Foreign keys.
--        -> which reference selector each form still needs.
--  4  CHECK constraints.
--        -> the ONLY place a status/type vocabulary can be established. Zero
--           rows for a column means the frontend must not assume one.
--  5  UNIQUE constraints.
--        -> which *_code columns are natural keys, and whether a blank one is
--           storable.
--  6  account_type_code values actually present.
--        -> the AR "Revenue account" filter matches REVENUE*/INCOME* by prefix
--           and OFFERS ANY UNTYPED ACCOUNT ON BOTH SIDES. This says whether
--           those prefixes match anything real.
--  7  document_sequence rows, and whether an AR_INVOICE scheme exists that
--     fn_mfin_issue_document_number can actually find.
--  8  Row counts, so "empty" is never inferred from an empty screen.
-- ============================================================================

with tables(name) as (
  values
    -- The eight flat master-data collections.
    ('legal_entity'), ('organization_location'), ('project'), ('payment_term'),
    ('tax_regime'), ('tax_jurisdiction'), ('tax_category'), ('currency'),
    -- The nine structured ones with their own screens.
    ('chart_of_accounts'), ('account'), ('accounting_book'),
    ('fiscal_calendar'), ('fiscal_year'), ('accounting_period'),
    ('tax_rate'), ('document_sequence'), ('code_list'), ('code_value')
),
present as (
  select t.name,
         to_regclass('druthion_test.' || quote_ident(t.name)) is not null as exists
  from tables t
),
cols as (
  select c.table_name, c.column_name, c.ordinal_position, c.data_type,
         c.is_nullable, c.column_default
  from information_schema.columns c
  join tables t on t.name = c.table_name
  where c.table_schema = 'druthion_test'
),

-- ── 0. Does the table exist at all? ─────────────────────────────────────────
s0 as (
  select 0 as ord, '0. TABLE PRESENT' as section, p.name as item,
         jsonb_build_object('exists', p.exists) as detail
  from present p
),

-- ── 1. ⚠️ THE REMAINING 23502s. Every NOT NULL column with NO default. ───────
--
-- A column here that no form collects is a refused create waiting to happen.
-- Read this section first; everything else is context for it.
s1 as (
  select 1, '1. NOT NULL, NO DEFAULT  <-- the remaining 23502 risk', p.name,
         coalesce(
           (select jsonb_agg(jsonb_build_object('column', c.column_name, 'type', c.data_type)
                             order by c.ordinal_position)
              from cols c
             where c.table_name = p.name
               and c.is_nullable = 'NO'
               and c.column_default is null),
           '[]'::jsonb)
  from present p where p.exists
),

-- ── 2. Audit columns. Settles the exclusion list, which is empty. ────────────
s2 as (
  select 2, '2. AUDIT COLUMNS', p.name,
         jsonb_build_object(
           'created_by', exists (select 1 from cols c where c.table_name = p.name and c.column_name = 'created_by'),
           'updated_by', exists (select 1 from cols c where c.table_name = p.name and c.column_name = 'updated_by'),
           'created_at_has_default', coalesce((select c.column_default is not null from cols c
                                                where c.table_name = p.name and c.column_name = 'created_at'), false),
           'updated_at_has_default', coalesce((select c.column_default is not null from cols c
                                                where c.table_name = p.name and c.column_name = 'updated_at'), false))
  from present p where p.exists
),

-- ── 3. Every column, with nullability and default. The full contract. ───────
s3 as (
  select 3, '3. FULL COLUMN CONTRACT', p.name,
         coalesce(
           (select jsonb_agg(jsonb_build_object(
                     'column', c.column_name, 'type', c.data_type,
                     'nullable', c.is_nullable = 'YES', 'default', c.column_default)
                   order by c.ordinal_position)
              from cols c where c.table_name = p.name),
           '[]'::jsonb)
  from present p where p.exists
),

-- ── 4. Foreign keys -- which selector each form needs. ──────────────────────
s4 as (
  select 4, '4. FOREIGN KEYS', p.name,
         coalesce(
           (select jsonb_agg(jsonb_build_object('constraint', con.conname,
                                                'definition', pg_get_constraintdef(con.oid))
                             order by con.conname)
              from pg_constraint con
              join pg_class cl on cl.oid = con.conrelid
              join pg_namespace n on n.oid = cl.relnamespace
             where n.nspname = 'druthion_test' and cl.relname = p.name and con.contype = 'f'),
           '[]'::jsonb)
  from present p where p.exists
),

-- ── 5. ⚠️ CHECK CONSTRAINTS -- THE ONLY PLACE A VOCABULARY CAN LIVE. ─────────
--
-- An empty array for a table means NOTHING defines the legal values of its
-- status, type or code columns. That is what `fiscal_year.status_code` turned
-- out to be, and the frontend must not invent one to fill the gap.
s5 as (
  select 5, '5. CHECK CONSTRAINTS  <-- an empty list means NO vocabulary exists', p.name,
         coalesce(
           (select jsonb_agg(jsonb_build_object('constraint', con.conname,
                                                'definition', pg_get_constraintdef(con.oid))
                             order by con.conname)
              from pg_constraint con
              join pg_class cl on cl.oid = con.conrelid
              join pg_namespace n on n.oid = cl.relnamespace
             where n.nspname = 'druthion_test' and cl.relname = p.name and con.contype = 'c'),
           '[]'::jsonb)
  from present p where p.exists
),

-- ── 6. UNIQUE / PRIMARY KEY -- which *_code columns are natural keys. ───────
s6 as (
  select 6, '6. UNIQUE AND PRIMARY KEY', p.name,
         coalesce(
           (select jsonb_agg(jsonb_build_object('constraint', con.conname,
                                                'definition', pg_get_constraintdef(con.oid))
                             order by con.conname)
              from pg_constraint con
              join pg_class cl on cl.oid = con.conrelid
              join pg_namespace n on n.oid = cl.relnamespace
             where n.nspname = 'druthion_test' and cl.relname = p.name and con.contype in ('u','p')),
           '[]'::jsonb)
  from present p where p.exists
),

-- ── 7. Row counts. "Empty" is measured, never inferred from a blank screen. ─
--
-- ⚠️ `query_to_xml` runs the per-table count inside a plain SELECT, so a table
--    that does not exist is skipped rather than aborting the whole audit.
s7 as (
  select 7, '7. ROW COUNTS', p.name,
         jsonb_build_object('rows',
           (xpath('/row/n/text()',
                  query_to_xml(format('select count(*) as n from druthion_test.%I', p.name),
                               false, true, '')))[1]::text::bigint)
  from present p where p.exists
),

-- ── 8. ⚠️ account_type_code -- the AR/AP account filter rests on these. ──────
--
-- `mfin-invoice-options.ts` offers an account as REVENUE when its type starts
-- with REVENUE or INCOME, and as expense/asset when it starts with EXPENSE,
-- ASSET or COST. Those prefixes are a GUESS about this column's vocabulary --
-- nothing in the repository enumerates it.
--
-- ⚠️ AND AN ACCOUNT WITH A NULL TYPE IS OFFERED ON BOTH SIDES. So if this comes
--    back mostly null, the "Revenue account" picker is in practice "any postable
--    account", and a sale can be booked to a bank account through the form.
s8 as (
  select 8 as ord,
         '8. account_type_code VALUES PRESENT  <-- the AR/AP filter depends on these' as section,
         'account' as item,
         jsonb_build_object(
           'distinct_values',
           coalesce((xpath('/row/v/text()',
             query_to_xml(
               'select coalesce(string_agg(distinct coalesce(account_type_code, ''(null)''), '' | ''), ''(no rows)'') as v '
               || 'from druthion_test.account', false, true, '')))[1]::text, '(table absent)'),
           'ar_filter_matches_prefix', 'REVENUE* or INCOME*',
           'ap_filter_matches_prefix', 'EXPENSE*, ASSET* or COST*',
           'null_type_is_offered_on_both_sides', true) as detail
  where exists (select 1 from present where name = 'account' and exists)
),

-- ── 9. Whether an AR_INVOICE scheme exists that the issuer can FIND. ────────
--
-- `fn_mfin_issue_document_number` matches organization_id, legal_entity_id,
-- document_type_code and fiscal_year_id EXACTLY, and a NULL matches nothing. A
-- scheme missing either uuid, or with a reset frequency that is not YEARLY or
-- NEVER, or with a null counter, displays as a healthy ACTIVE row and numbers
-- no document, ever.
s9 as (
  select 9 as ord,
         '9. document_sequence ROWS  <-- NULL entity/year/reset/next = unusable' as section,
         'document_sequence' as item,
         jsonb_build_object('rows',
           coalesce((xpath('/row/v/text()',
             query_to_xml(
               'select coalesce(string_agg('
               || 'document_type_code'
               || ' || '' | entity='' || coalesce(legal_entity_id::text, ''NULL-UNUSABLE'')'
               || ' || '' | year='' || coalesce(fiscal_year_id::text, ''NULL-UNUSABLE'')'
               || ' || '' | reset='' || coalesce(reset_frequency, ''NULL-REFUSED'')'
               || ' || '' | next='' || coalesce(next_number::text, ''NULL-REFUSED'')'
               || ' || '' | status='' || coalesce(status, ''NULL''), '' ;; '' order by document_type_code), ''(no rows)'') as v '
               || 'from druthion_test.document_sequence', false, true, '')))[1]::text, '(table absent)')) as detail
  where exists (select 1 from present where name = 'document_sequence' and exists)
)

select ord, section, item, detail
from (
  select * from s0 union all select * from s1 union all select * from s2 union all
  select * from s3 union all select * from s4 union all select * from s5 union all
  select * from s6 union all select * from s7 union all select * from s8 union all
  select * from s9
) parts(ord, section, item, detail)
order by ord, item;

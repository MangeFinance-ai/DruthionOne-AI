-- ═════════════════════════════════════════════════════════════════════════════
-- MFIN PARTY CONTRACT PROBE — READ ONLY. Changes nothing. Safe on live.
-- ═════════════════════════════════════════════════════════════════════════════
--
-- Paste into Supabase → SQL Editor → Run. It returns ONE table.
--
-- Why it exists: the MFIN party form cannot create a customer or a vendor. The
-- live database answered
--
--     23502  null value in column "default_currency_code" of relation "customer"
--
-- and the frontend's own record of the table (`src/features/parties/types/
-- party.types.ts`) types FOUR party columns non-null, of which the form now
-- sends three as NULL. Before anything is changed, this establishes what the
-- live schema actually says — because the frontend contract has demonstrably
-- drifted from it, and the live schema is the evidence.
--
-- ⚠️ IT SELECTS ONLY. No DDL, no DML, no locks beyond a read. It is safe to run
--    against production and safe to run twice.
--
-- Sections returned, in order:
--   1. COLUMN         type / nullable / default / identity, for the 8 columns
--   2. CONSTRAINT     every PK, FK, UNIQUE and CHECK on customer and vendor
--   3. TRIGGER        anything that might populate a column server-side
--   4. NOT-NULL GAP   ⚠️ every NOT NULL column with no default, on both tables —
--                     this is the complete list of "what 23502s next"
--   5. DATA           row counts and NULL counts for the 8 columns
--   6. VALUES         distinct values of the coded columns, for CHECK inference
--
-- ⚠️ Sections 5 and 6 read through the SQL Editor, which is NOT subject to RLS —
--    so they describe every row in the table, not only the rows the app's
--    signed-in user can see. That is what "do existing rows contain NULL" means
--    here, and it is deliberately a different question from what the E2E's
--    residue audit answers through the UI.

with targets(tbl, col) as (
  values
    ('customer', 'legal_entity_id'),
    ('customer', 'default_currency_code'),
    ('customer', 'payment_term_id'),
    ('customer', 'receivable_account_id'),
    ('vendor',   'legal_entity_id'),
    ('vendor',   'default_currency_code'),
    ('vendor',   'payment_term_id'),
    ('vendor',   'payable_account_id')
),

-- ⚠️ COUNTED SEPARATELY FROM THE COLUMN LIST, so that an EMPTY TABLE still
--    reports a row per column instead of silently reporting nothing. The vendor
--    table is empty in the tenant under test; a section that vanished there
--    would read as "not checked", which is the failure mode this whole
--    investigation exists to stop.
null_counts as (
  select 'customer'::text as tbl, k.key as col,
         count(*) filter (where k.value = 'null'::jsonb) as nulls
  from druthion_test.customer t, lateral jsonb_each(to_jsonb(t)) k
  group by k.key
  union all
  select 'vendor', k.key, count(*) filter (where k.value = 'null'::jsonb)
  from druthion_test.vendor t, lateral jsonb_each(to_jsonb(t)) k
  group by k.key
),
row_counts as (
  select 'customer'::text as tbl, count(*) as n from druthion_test.customer
  union all
  select 'vendor', count(*) from druthion_test.vendor
)

-- ── 1. The eight columns ────────────────────────────────────────────────────
select
  '1. COLUMN'                                   as section,
  t.tbl                                         as subject,
  t.col                                         as item,
  coalesce(c.data_type, '⚠️ COLUMN NOT FOUND')  as fact,
  coalesce(c.is_nullable, '—')                  as value,
  coalesce('default=' || c.column_default, 'no default')
    || case when c.is_identity = 'YES' then ' · IDENTITY' else '' end
    || case when c.is_generated <> 'NEVER' then ' · GENERATED' else '' end as note
from targets t
left join information_schema.columns c
  on  c.table_schema = 'druthion_test'
  and c.table_name   = t.tbl
  and c.column_name  = t.col

union all

-- ── 2. Every constraint on both tables ──────────────────────────────────────
-- ⚠️ ALL of them, not only those on the eight columns. A CHECK on `status` or
--    `w9_status` refuses a write just as firmly as a NOT NULL, and the MFIN form
--    sends `w9_status = ''` where the Administration form sends 'NOT_REQUIRED'.
select
  '2. CONSTRAINT',
  rel.relname,
  con.conname,
  case con.contype
    when 'p' then 'PRIMARY KEY' when 'f' then 'FOREIGN KEY'
    when 'u' then 'UNIQUE'      when 'c' then 'CHECK'
    else con.contype::text end,
  coalesce(string_agg(att.attname, ', ' order by att.attnum), '—'),
  pg_get_constraintdef(con.oid)
from pg_constraint con
join pg_class     rel on rel.oid = con.conrelid
join pg_namespace ns  on ns.oid  = rel.relnamespace and ns.nspname = 'druthion_test'
left join lateral unnest(con.conkey) as k(attnum) on true
left join pg_attribute att on att.attrelid = rel.oid and att.attnum = k.attnum
where rel.relname in ('customer', 'vendor')
group by rel.relname, con.conname, con.contype, con.oid

union all

-- ── 3. Triggers that could populate a column ────────────────────────────────
select
  '3. TRIGGER', rel.relname, tg.tgname, 'trigger', '—', pg_get_triggerdef(tg.oid)
from pg_trigger tg
join pg_class     rel on rel.oid = tg.tgrelid
join pg_namespace ns  on ns.oid  = rel.relnamespace and ns.nspname = 'druthion_test'
where rel.relname in ('customer', 'vendor')
  and not tg.tgisinternal

union all

-- ── 4. ⚠️ EVERY NOT NULL COLUMN WITH NO DEFAULT ─────────────────────────────
-- The point of the whole probe: fixing one column and rerunning only finds the
-- next one. This is the entire remaining list, in one pass.
select
  '4. NOT-NULL GAP', c.table_name, c.column_name, c.data_type, 'NOT NULL',
  'no default — the writer must supply it'
from information_schema.columns c
where c.table_schema = 'druthion_test'
  and c.table_name in ('customer', 'vendor')
  and c.is_nullable = 'NO'
  and c.column_default is null
  and c.is_identity = 'NO'
  and c.is_generated = 'NEVER'

union all

-- ── 5. What the existing rows hold ──────────────────────────────────────────
-- ⚠️ Through `to_jsonb`, so a column that does not exist is simply absent from
--    the output instead of aborting the whole script.
-- ⚠️ THREE DIFFERENT ANSWERS, NOT TWO. "The column does not exist", "the table is
--    empty" and "no row holds NULL" are distinct facts, and collapsing the middle
--    one into either of the others is how a report states something untrue. The
--    vendor table IS empty in the tenant under test, so this is not hypothetical.
select
  '5. DATA', t.tbl, t.col,
  'rows with NULL',
  case
    when col_exists.column_name is null then '⚠️ COLUMN NOT FOUND'
    when coalesce(rc.n, 0) = 0        then 'n/a — table is empty'
    else coalesce(nc.nulls::text, '0')
  end,
  coalesce(rc.n, 0)::text || ' row(s) in the table'
from targets t
left join information_schema.columns col_exists
  on  col_exists.table_schema = 'druthion_test'
  and col_exists.table_name   = t.tbl
  and col_exists.column_name  = t.col
left join row_counts  rc on rc.tbl = t.tbl
left join null_counts nc on nc.tbl = t.tbl and nc.col = t.col

union all

-- ── 6. Distinct values of the coded columns ─────────────────────────────────
-- Tells you what a CHECK would accept even if no CHECK is declared, and whether
-- `w9_status = ''` — which the MFIN form sends — occurs anywhere in real data.
select
  '6. VALUES', 'customer', k.key, 'distinct value',
  coalesce(k.value #>> '{}', '(null)'), count(*)::text || ' row(s)'
from druthion_test.customer t, lateral jsonb_each(to_jsonb(t)) k
where k.key in ('default_currency_code', 'status')
group by k.key, k.value

union all

select
  '6. VALUES', 'vendor', k.key, 'distinct value',
  coalesce(k.value #>> '{}', '(null)'), count(*)::text || ' row(s)'
from druthion_test.vendor t, lateral jsonb_each(to_jsonb(t)) k
where k.key in ('default_currency_code', 'status', 'w9_status')
group by k.key, k.value

order by 1, 2, 3, 5;

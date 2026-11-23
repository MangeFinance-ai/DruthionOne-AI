-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 15. VALUES ACTUALLY PRESENT in the status-shaped columns.
--
-- *** READ THIS BEFORE READING THE OUTPUT. ***
-- This lists the values that EXIST. It CANNOT list the values that are ALLOWED.
-- Only a CHECK constraint (file 02) or a product decision establishes a
-- vocabulary. Treat every row here as a LOWER BOUND and never as the vocabulary
-- itself -- a gate written against a guessed value FAILS OPEN, because an
-- unrecognised code sails straight past `<> 'CLOSED'`.
--
-- IMPLEMENTATION NOTE: the psql edition used a DO block with RAISE NOTICE, which
-- returns NO RESULT SET in the Supabase SQL Editor. This rewrites it with
-- query_to_xml(), which runs the per-column dynamic query inside a plain SELECT
-- and gives the answers back as rows. Still strictly read-only, and it probes
-- only columns that actually exist, so a column absent from a table is skipped
-- rather than erroring.
with cols as (
  select c.relname as tbl, a.attname as col
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
  where n.nspname = 'druthion_test'
    and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
    and a.attname in ('status','status_code','approval_status','match_status',
                      'line_purpose','exchange_rate_source',
                      'transaction_currency_code','functional_currency_code')
), probed as (
  select tbl, col,
         query_to_xml(
           format('select count(*) as n, '
               || 'coalesce(string_agg(distinct coalesce(%I::text, ''(null)''), '' | ''), ''(no rows)'') as vals '
               || 'from druthion_test.%I', col, tbl),
           false, true, '') as x
  from cols
)
select tbl as table_name,
       col as column_name,
       (xpath('/row/n/text()', x))[1]::text::bigint as row_count,
       (xpath('/row/vals/text()', x))[1]::text      as distinct_values_present
from probed
order by 1, 2;

-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 14. COLUMN COMMENTS -- the cheapest documentation there is, if anyone wrote
--     any. Often empty; worth one query to find out.
select c.relname as table_name,
       a.attname as column_name,
       col_description(c.oid, a.attnum) as comment
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
  and col_description(c.oid, a.attnum) is not null
order by 1, a.attnum;

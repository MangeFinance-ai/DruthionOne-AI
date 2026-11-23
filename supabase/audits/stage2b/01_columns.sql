-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 01. EVERY COLUMN: type, nullability, default, generated, identity.
--
-- The spine of the audit. `column_default` and `generated` are the two that
-- decide whether a column is the client's to send AT ALL:
--   * a DEFAULT the form also sends -> the form silently overrides the server
--   * GENERATED STORED               -> writing it is an ERROR, not an override
select c.relname                                          as table_name,
       a.attnum                                           as ord,
       a.attname                                          as column_name,
       format_type(a.atttypid, a.atttypmod)               as data_type,
       case when a.attnotnull then 'NOT NULL' else '' end as nullability,
       coalesce(pg_get_expr(d.adbin, d.adrelid), '')      as column_default,
       case a.attgenerated when 's' then 'GENERATED STORED' else '' end as generated,
       case a.attidentity when 'a' then 'IDENTITY ALWAYS'
                          when 'd' then 'IDENTITY BY DEFAULT' else '' end as identity
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
left join pg_attrdef d on d.adrelid = c.oid and d.adnum = a.attnum
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by c.relname, a.attnum;

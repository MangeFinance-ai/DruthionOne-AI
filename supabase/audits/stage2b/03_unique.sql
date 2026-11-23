-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 03. UNIQUE CONSTRAINTS *AND* UNIQUE INDEXES, in one result set.
--
-- Both, because a unique INDEX enforces uniqueness without being a CONSTRAINT,
-- and a PARTIAL unique index (`where status_code <> 'VOID'`) is exactly how a
-- "unique per non-void document" rule would be written. Reading pg_constraint
-- alone would miss it.
--
-- THE QUESTION THIS ANSWERS: is the duplicate-invoice-number rule -- which the
-- prototype enforces client-side, where it is a race and not a rule -- actually
-- enforced by the database, and at what scope (organization? vendor? legal
-- entity? fiscal year?). Read the scope off the index definition; do not assume.
select 'CONSTRAINT' as source,
       c.relname    as table_name,
       con.conname  as object_name,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype in ('u','p')
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
union all
select 'INDEX', c.relname, i.relname, pg_get_indexdef(x.indexrelid)
from pg_index x
join pg_class c on c.oid = x.indrelid
join pg_class i on i.oid = x.indexrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and x.indisunique
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 2, 1, 3;

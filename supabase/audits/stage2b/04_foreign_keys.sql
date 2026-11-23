-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 04. FOREIGN KEYS -- what each lookup column actually points at, and the
--     delete/update rules. ON DELETE CASCADE on the line->header FK matters:
--     it decides whether deleting a header silently takes its lines with it.
select c.relname as table_name,
       con.conname as constraint_name,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype = 'f'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

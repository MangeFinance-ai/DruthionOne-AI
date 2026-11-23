-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 02. CHECK CONSTRAINTS.
--
-- Every one is a rule the write contract must respect, or the insert fails at
-- runtime with a constraint name no screen can translate. This is also the ONLY
-- authoritative source for the allowed values of status_code, approval_status
-- and match_status -- values merely PRESENT in the data (file 15) are a lower
-- bound on the vocabulary, never the vocabulary itself.
select c.relname as table_name,
       con.conname as constraint_name,
       pg_get_constraintdef(con.oid) as definition
from pg_constraint con
join pg_class c on c.oid = con.conrelid
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test' and con.contype = 'c'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

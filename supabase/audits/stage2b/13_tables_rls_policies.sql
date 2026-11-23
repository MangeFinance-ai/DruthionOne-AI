-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 13. THE FOUR TABLES: existence, RLS state, policy count, approximate size.
--
-- Confirms Stage 2A is live on these tables before anything is designed on top
-- of it. approx_rows is pg_class.reltuples -- a planner estimate, not a count.
select c.relname as table_name,
       c.relrowsecurity as rls_enabled,
       c.relforcerowsecurity as rls_forced,
       (select count(*) from pg_policy p where p.polrelid = c.oid) as policies,
       c.reltuples::bigint as approx_rows
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1;

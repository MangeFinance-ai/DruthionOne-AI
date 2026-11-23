-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 10. RULES on the six tables.
--
-- Rare, and catastrophic to miss: a RULE silently REWRITES a write into
-- something else. An INSERT that appears to succeed may have gone somewhere
-- other than where it was aimed. An empty result here is the expected answer
-- and is worth confirming rather than assuming.
select c.relname as table_name,
       r.rulename,
       pg_get_ruledef(r.oid) as definition
from pg_rewrite r
join pg_class c on c.oid = r.ev_class
join pg_namespace n on n.oid = c.relnamespace
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                    'payment_allocation','receipt_allocation')
  and r.rulename <> '_RETURN'
order by 1, 2;

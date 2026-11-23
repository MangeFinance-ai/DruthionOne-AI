-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 06. BODIES of the trigger functions from file 05.
--
-- pg_get_triggerdef NAMES a function without showing what it does. A trigger
-- called trg_ar_invoice_biu tells you nothing about whether it stamps a number,
-- recomputes totals or writes an audit column -- and each of those changes the
-- write contract differently.
select distinct
       fn.proname as function_name,
       pg_get_functiondef(fn.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
join pg_proc fn on fn.oid = t.tgfoid
where n.nspname = 'druthion_test' and not t.tgisinternal
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1;

-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 05. TRIGGERS ON THE FOUR INVOICE TABLES.
--
-- If a trigger stamps a number, recomputes totals, or writes audit columns,
-- then a client sending those values is FIGHTING it -- and one of the two wins
-- silently. This file names them; file 06 shows what they do.
select c.relname as table_name,
       t.tgname  as trigger_name,
       fn.proname as function_name,
       pg_get_triggerdef(t.oid) as definition
from pg_trigger t
join pg_class c on c.oid = t.tgrelid
join pg_namespace n on n.oid = c.relnamespace
join pg_proc fn on fn.oid = t.tgfoid
where n.nspname = 'druthion_test' and not t.tgisinternal
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by 1, 2;

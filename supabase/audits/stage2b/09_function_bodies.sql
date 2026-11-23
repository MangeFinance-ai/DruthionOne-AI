-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 09. BODIES of the functions from file 08, plus every trigger function on the
--     six tables even when its text does not name them (dynamic SQL).
--
-- If a create-invoice RPC exists, its body IS the write contract.
select distinct
       n.nspname as schema,
       p.proname as function_name,
       pg_get_functiondef(p.oid) as definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname not in ('pg_catalog','information_schema')
  and (
    (p.prokind = 'f'
     and (p.prosrc ilike '%ar_invoice%' or p.prosrc ilike '%ap_invoice%'
       or p.prosrc ilike '%payment_allocation%' or p.prosrc ilike '%receipt_allocation%'))
    or p.oid in (
      select t.tgfoid from pg_trigger t
      join pg_class c on c.oid = t.tgrelid
      join pg_namespace tn on tn.oid = c.relnamespace
      where tn.nspname = 'druthion_test' and not t.tgisinternal
        and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                          'payment_allocation','receipt_allocation'))
  )
order by 1, 2;

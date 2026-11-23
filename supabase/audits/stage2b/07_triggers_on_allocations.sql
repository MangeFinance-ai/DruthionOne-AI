-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 07. *** THE MOST IMPORTANT FILE IN THIS AUDIT. ***
--
-- TRIGGERS ON THE ALLOCATION TABLES, AND ANY TRIGGER ANYWHERE WHOSE FUNCTION
-- WRITES TO THE INVOICE TABLES.
--
-- File 05 cannot see these. If paid_txn_amount / outstanding_txn_amount are
-- maintained automatically, the trigger doing it almost certainly lives on
-- receipt_allocation or payment_allocation -- because that is where the event
-- happens, not on the invoice.
--
-- A hit here settles the paid/outstanding question outright: it means those
-- columns are STORED AND MAINTAINED, and nothing else may ever write them.
--
-- Two rules are UNIONed on purpose, and the `reason` column says which fired:
--   ON_ALLOCATION_TABLE -- every trigger on the two allocation tables,
--                          regardless of what its body says. Catches a function
--                          that reaches the invoice through dynamic SQL, which
--                          a body-text search would miss.
--   WRITES_INVOICE      -- a trigger on any OTHER table whose function text
--                          mentions an invoice table.
-- A trigger matching BOTH rules is ONE row reading
-- 'ON_ALLOCATION_TABLE + WRITES_INVOICE' -- the strongest signal this audit can
-- produce, and clearer than the same trigger listed twice.
select string_agg(distinct m.reason, ' + ' order by m.reason) as reason,
       m.trigger_on_table,
       m.trigger_name,
       m.function_name,
       m.definition
from (
  select 'ON_ALLOCATION_TABLE' as reason,
         c.relname  as trigger_on_table,
         t.tgname   as trigger_name,
         fn.proname as function_name,
         pg_get_triggerdef(t.oid) as definition
  from pg_trigger t
  join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  join pg_proc fn on fn.oid = t.tgfoid
  where n.nspname = 'druthion_test' and not t.tgisinternal
    and c.relname in ('payment_allocation','receipt_allocation')
  union all
  select 'WRITES_INVOICE', c.relname, t.tgname, fn.proname, pg_get_triggerdef(t.oid)
  from pg_trigger t
  join pg_class c on c.oid = t.tgrelid
  join pg_namespace n on n.oid = c.relnamespace
  join pg_proc fn on fn.oid = t.tgfoid
  where n.nspname = 'druthion_test' and not t.tgisinternal
    and c.relname not in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
    and (fn.prosrc ilike '%ar_invoice%' or fn.prosrc ilike '%ap_invoice%')
) m
group by m.trigger_on_table, m.trigger_name, m.function_name, m.definition
order by 2, 3;

-- Stage 2C audit 18 -- triggers on the eight transaction tables.
--
-- Stage 2B found none on the invoice tables. If a trigger exists on an
-- allocation table, something already maintains balances and the whole Stage 2C
-- cache design has a competitor that must be reconciled before anything is built.
--
-- READ-ONLY. ONE result set.
select
  cl.relname                        as table_name,
  tg.tgname                         as trigger_name,
  case when tg.tgenabled = 'D' then 'DISABLED' else 'enabled' end as state,
  pg_get_triggerdef(tg.oid)         as definition
from pg_trigger tg
join pg_class cl on cl.oid = tg.tgrelid
join pg_namespace n on n.oid = cl.relnamespace
where n.nspname = 'druthion_test'
  and not tg.tgisinternal
  and cl.relname in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by cl.relname, tg.tgname;

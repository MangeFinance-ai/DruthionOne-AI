-- Stage 2C audit 04 -- indexes, in full.
--
-- Two things this decides: whether the balance aggregates
-- (SUM by ar_invoice_id / receipt_id) already have support, and whether any
-- uniqueness Stage 2C plans to add already exists under another name.
--
-- READ-ONLY. ONE result set.
select
  i.tablename   as table_name,
  i.indexname   as index_name,
  i.indexdef    as definition
from pg_indexes i
where i.schemaname = 'druthion_test'
  and i.tablename in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ap_invoice')
order by i.tablename, i.indexname;

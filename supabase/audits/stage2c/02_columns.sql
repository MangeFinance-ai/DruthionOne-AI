-- Stage 2C audit 02 -- the REAL column list.
--
-- ⚠️ This is the file that replaces guesswork. Stage 2A's fixture said outright
--    that its non-key columns were placeholders, so `allocated_amount`,
--    `amount`, every status column and every currency column on the four
--    settlement tables is unconfirmed until this returns.
--
-- READ-ONLY. ONE result set.
select
  c.table_name,
  c.ordinal_position                        as pos,
  c.column_name,
  c.data_type
    || coalesce('(' || c.numeric_precision || ',' || c.numeric_scale || ')', '')
    || coalesce('(' || c.character_maximum_length || ')', '')  as type_full,
  c.is_nullable,
  c.column_default,
  c.is_generated,
  c.identity_generation
from information_schema.columns c
where c.table_schema = 'druthion_test'
  and c.table_name in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ap_invoice')
order by c.table_name, c.ordinal_position;

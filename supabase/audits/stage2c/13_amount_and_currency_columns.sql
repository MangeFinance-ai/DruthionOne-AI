-- Stage 2C audit 13 -- section H. The REAL amount and currency columns.
--
-- ⚠️ `allocated_amount` is named in the Stage 2A fixture and NOWHERE ELSE that
--    has been verified. It may not exist. It may be called something else. Its
--    scale may not match ar_invoice's numeric(18,2) -- and a settlement column
--    with a smaller scale than the invoice it settles rounds money silently.
--
-- Lists every numeric and every currency-shaped column on the settlement
-- tables, next to the invoice columns they must reconcile against.
--
-- READ-ONLY. ONE result set.
select
  c.table_name,
  c.column_name,
  c.data_type
    || coalesce('(' || c.numeric_precision || ',' || c.numeric_scale || ')', '')  as type_full,
  c.numeric_scale,
  c.is_nullable,
  c.column_default,
  case
    when c.table_name in ('ar_invoice','ap_invoice') then 'invoice side (reference)'
    when c.numeric_scale is not null and c.numeric_scale <> 2
      then '⚠️ scale is not 2 -- compare against the invoice scale below'
    else 'settlement side'
  end as note
from information_schema.columns c
where c.table_schema = 'druthion_test'
  and c.table_name in ('payment','payment_allocation','receipt','receipt_allocation',
                       'ar_invoice','ap_invoice')
  and ( c.data_type in ('numeric','money','integer','bigint','double precision','real')
        or c.column_name like '%currency%'
        or c.column_name like '%amount%'
        or c.column_name like '%rate%' )
order by
  case when c.table_name in ('ar_invoice','ap_invoice') then 2 else 1 end,
  c.table_name, c.ordinal_position;

-- Stage 2C audit 16 -- ⚠️ ARE THE LIVE INVOICE BALANCES ALREADY WRONG?
--
-- The premise of this whole stage is that paid_txn_amount /
-- outstanding_txn_amount are trustworthy because nothing has written an
-- allocation yet. This checks the premise against the data rather than
-- assuming it.
--
-- ⚠️ It depends on `receipt_allocation.allocated_amount`, which is UNCONFIRMED
--    -- named only in a fixture whose own header calls its non-key columns
--    placeholders. So the file does not simply reference it: it checks first,
--    and if anything is missing it RETURNS A ROW SAYING WHICH, rather than
--    failing with a bare "column does not exist" that tells you nothing about
--    the other three objects.
--
--    A single row reading NOT RUNNABLE is a real finding, not a broken file.
--    Send it back as-is.
--
-- READ-ONLY. ONE result set.
with required(object_kind, object_name, present) as (
  select 'table', 'ar_invoice',
         to_regclass('druthion_test.ar_invoice') is not null
  union all
  select 'table', 'receipt_allocation',
         to_regclass('druthion_test.receipt_allocation') is not null
  union all
  select 'column', 'receipt_allocation.allocated_amount',
         exists (select 1 from information_schema.columns
                  where table_schema='druthion_test' and table_name='receipt_allocation'
                    and column_name='allocated_amount')
  union all
  select 'column', 'receipt_allocation.ar_invoice_id',
         exists (select 1 from information_schema.columns
                  where table_schema='druthion_test' and table_name='receipt_allocation'
                    and column_name='ar_invoice_id')
  union all
  select 'column', 'ar_invoice.paid_txn_amount',
         exists (select 1 from information_schema.columns
                  where table_schema='druthion_test' and table_name='ar_invoice'
                    and column_name='paid_txn_amount')
  union all
  select 'column', 'ar_invoice.outstanding_txn_amount',
         exists (select 1 from information_schema.columns
                  where table_schema='druthion_test' and table_name='ar_invoice'
                    and column_name='outstanding_txn_amount')
),
missing as (select string_agg(object_kind || ' ' || object_name, ', ' order by object_name)
                     as names from required where not present),
recon as (
  -- ⚠️ Same empty-document guard as file 14: an AR table with no rows would
  --    otherwise raise 'Document is empty' instead of reporting 'no invoices'.
  select coalesce(nullif(query_to_xml($q$
      select i.invoice_number                                as invoice_number,
             i.total_txn_amount::text                        as total,
             i.paid_txn_amount::text                         as stored_paid,
             i.outstanding_txn_amount::text                  as stored_outstanding,
             coalesce(sum(ra.allocated_amount), 0)::text     as derived_allocated,
             (i.total_txn_amount - coalesce(sum(ra.allocated_amount), 0))::text
                                                             as derived_outstanding,
             case when i.paid_txn_amount = coalesce(sum(ra.allocated_amount), 0)
                   and i.outstanding_txn_amount
                       = i.total_txn_amount - coalesce(sum(ra.allocated_amount), 0)
                  then 'consistent'
                  else 'MISMATCH - this invoice displays a balance that is not true'
             end                                             as verdict
        from druthion_test.ar_invoice i
        left join druthion_test.receipt_allocation ra on ra.ar_invoice_id = i.id
       group by i.id, i.invoice_number, i.total_txn_amount,
                i.paid_txn_amount, i.outstanding_txn_amount
       order by 7, 1
       limit 500
    $q$, false, true, '')::text, ''), '<empty/>')::xml as x
  where not exists (select 1 from required where not present)
)
select
  coalesce((xpath('//invoice_number/text()', t.row))[1]::text,
           '-- NOT RUNNABLE --')                                  as invoice_number,
  coalesce((xpath('//total/text()', t.row))[1]::text,
           'missing: ' || m.names)                                as total,
  (xpath('//stored_paid/text()', t.row))[1]::text                 as stored_paid,
  (xpath('//stored_outstanding/text()', t.row))[1]::text          as stored_outstanding,
  (xpath('//derived_allocated/text()', t.row))[1]::text           as derived_allocated,
  (xpath('//derived_outstanding/text()', t.row))[1]::text         as derived_outstanding,
  coalesce((xpath('//verdict/text()', t.row))[1]::text,
           'The objects named above do not exist. That IS the finding - report it unchanged.')
                                                                  as verdict
from missing m
full outer join (
  select r.row from recon, unnest(xpath('//row', recon.x)) as r(row)
) t on true
where m.names is not null or t.row is not null;

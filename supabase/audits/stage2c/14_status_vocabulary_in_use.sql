-- Stage 2C audit 14 -- what status values actually EXIST in the data.
--
-- ⚠️ This lists values PRESENT. It cannot list values ALLOWED -- Stage 2B's
--    audit found no CHECK constraints and no vocabulary table, so "allowed" is
--    a decision nobody has written down. Do not read this as a vocabulary.
--
-- It matters for one locked rule: "refuse allocation to a non-ACTIVE invoice"
-- needs to know what non-ACTIVE looks like here.
--
-- Uses query_to_xml so a table or column that does not exist is skipped rather
-- than raising -- the pack must survive a schema that differs from the guess.
--
-- READ-ONLY. ONE result set.
with targets(table_name, column_name) as (
  values ('payment','status'), ('payment','status_code'),
         ('receipt','status'), ('receipt','status_code'),
         ('payment_allocation','status'), ('payment_allocation','status_code'),
         ('receipt_allocation','status'), ('receipt_allocation','status_code'),
         ('ar_invoice','status'), ('ar_invoice','status_code'),
         ('ap_invoice','status'), ('ap_invoice','status_code')
),
existing as (
  select t.table_name, t.column_name
  from targets t
  join information_schema.columns c
    on c.table_schema = 'druthion_test'
   and c.table_name = t.table_name
   and c.column_name = t.column_name
),
sampled as (
  select e.table_name, e.column_name,
         -- ⚠️ coalesce/nullif guard: query_to_xml returns an EMPTY document for a
         --    zero-row query and xpath() then raises 'Document is empty'. An empty
         --    table is the likeliest thing this audit will meet, so the guard is
         --    not defensive padding -- without it the file fails on the normal case.
         coalesce(nullif(query_to_xml(
           format('select coalesce(%I::text, ''<NULL>'') as v, count(*) as n
                     from druthion_test.%I group by 1 order by 2 desc limit 25',
                  e.column_name, e.table_name),
           false, true, '')::text, ''), '<empty/>')::xml as x
  from existing e
)
select
  s.table_name,
  s.column_name,
  (xpath('//v/text()', t.row))[1]::text  as value_present,
  (xpath('//n/text()', t.row))[1]::text  as row_count
from sampled s
cross join lateral unnest(xpath('//row', s.x)) as t(row)
order by s.table_name, s.column_name,
         ((xpath('//n/text()', t.row))[1]::text)::bigint desc;

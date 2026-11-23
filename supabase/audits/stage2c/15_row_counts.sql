-- Stage 2C audit 15 -- how much real data is in each table.
--
-- Decides two things:
--   · whether the open INSERT grant has already been USED -- a non-zero
--     allocation count with zero maintenance means live invoice balances are
--     ALREADY wrong, which changes this from a hardening task to an incident;
--   · whether Stage 2C's constraints are free to add (they are, while empty).
--
-- Exact counts, not planner estimates. query_to_xml so absent tables are
-- reported as absent rather than raising.
--
-- READ-ONLY. ONE result set.
with candidates(table_name) as (
  values ('payment'), ('payment_allocation'), ('receipt'), ('receipt_allocation'),
         ('ar_invoice'), ('ar_invoice_line'), ('ap_invoice'), ('ap_invoice_line')
),
present as (
  select c.table_name,
         query_to_xml(format('select count(*) as n from druthion_test.%I', c.table_name),
                      false, true, '') as x
  from candidates c
  where to_regclass('druthion_test.' || quote_ident(c.table_name)) is not null
)
select
  c.table_name,
  case when p.table_name is null then 'ABSENT' else 'present' end as presence,
  coalesce((xpath('//n/text()', p.x))[1]::text, '-')              as exact_row_count,
  case
    when c.table_name in ('payment_allocation','receipt_allocation')
         and coalesce((xpath('//n/text()', p.x))[1]::text, '0') <> '0'
      then '⚠️ ALLOCATIONS ALREADY EXIST -- see file 16 before anything else'
    else ''
  end                                                             as flag
from candidates c
left join present p on p.table_name = c.table_name
order by c.table_name;

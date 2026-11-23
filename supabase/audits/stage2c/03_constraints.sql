-- Stage 2C audit 03 -- every constraint, with its full definition.
--
-- Stage 2B's audit found NO check constraints on the invoice tables and no
-- stored status vocabulary. This asks the same question of the settlement
-- tables, and also surfaces any uniqueness that already exists.
--
-- READ-ONLY. ONE result set.
select
  rel.relname                       as table_name,
  con.conname                       as constraint_name,
  case con.contype
    when 'p' then 'PRIMARY KEY' when 'f' then 'FOREIGN KEY'
    when 'u' then 'UNIQUE'      when 'c' then 'CHECK'
    when 'x' then 'EXCLUDE'     else con.contype::text end as constraint_type,
  pg_get_constraintdef(con.oid)     as definition,
  con.convalidated                  as validated
from pg_constraint con
join pg_class rel on rel.oid = con.conrelid
join pg_namespace n on n.oid = rel.relnamespace
where n.nspname = 'druthion_test'
  and rel.relname in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ap_invoice')
order by rel.relname,
         case con.contype when 'p' then 1 when 'u' then 2 when 'f' then 3
                          when 'c' then 4 else 5 end,
         con.conname;

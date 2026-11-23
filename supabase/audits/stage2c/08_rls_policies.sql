-- Stage 2C audit 08 -- the actual policies on the eight transaction tables.
--
-- Stage 2A should show 24 (three per table: SELECT, INSERT, UPDATE, and NO
-- DELETE policy anywhere). Anything else means the live database is not in the
-- state the migration left it.
--
-- READ-ONLY. ONE result set.
select
  p.tablename   as table_name,
  p.policyname  as policy_name,
  p.cmd         as command,
  p.permissive,
  array_to_string(p.roles, ', ') as applies_to_roles,
  p.qual        as using_expression,
  p.with_check  as with_check_expression
from pg_policies p
where p.schemaname = 'druthion_test'
  and p.tablename in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by p.tablename,
         case p.cmd when 'SELECT' then 1 when 'INSERT' then 2
                    when 'UPDATE' then 3 when 'DELETE' then 4 else 5 end,
         p.policyname;

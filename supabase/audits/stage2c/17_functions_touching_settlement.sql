-- Stage 2C audit 17 -- section F. Does any function already own allocation
-- writes, or write the invoice balance columns?
--
-- The repo says no. This asks the DATABASE, because a function can exist live
-- without ever having been in the repo -- pasted into the SQL Editor, left over
-- from an experiment, or installed by another tool.
--
-- Scans every function body in druthion_test for the settlement tables and the
-- two balance columns.
--
-- READ-ONLY. ONE result set.
select
  p.proname                                   as function_name,
  pg_get_function_identity_arguments(p.oid)   as arguments,
  p.prosecdef                                 as security_definer,
  pg_get_userbyid(p.proowner)                 as owner,
  array_to_string(p.proconfig, ', ')          as config,
  case when p.prosrc ~* '(insert|update|delete)\s+(into\s+)?[a-z_."]*\m(payment_allocation|receipt_allocation)\M'
       then 'WRITES an allocation table'
       when p.prosrc ~* '(insert|update|delete)\s+(into\s+)?[a-z_."]*\m(payment|receipt)\M'
       then 'writes payment/receipt'
       when p.prosrc ~* 'paid_txn_amount|outstanding_txn_amount'
       then 'touches the invoice balance columns'
       else 'mentions only' end               as what_it_does,
  coalesce((select string_agg(coalesce(g.rolname,'PUBLIC') || ':' || a.privilege_type, ', ')
              from aclexplode(p.proacl) a left join pg_roles g on g.oid = a.grantee), 'default ACL')
                                              as execute_grants
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'druthion_test'
  and p.prosrc ~* '\m(payment_allocation|receipt_allocation|paid_txn_amount|outstanding_txn_amount)\M'
order by p.proname;

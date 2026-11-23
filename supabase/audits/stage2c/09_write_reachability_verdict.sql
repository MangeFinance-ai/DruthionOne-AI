-- Stage 2C audit 09 -- grant AND policy, combined into one verdict per table.
--
-- ⚠️ A write needs BOTH. Either alone proves nothing:
--      grant without policy -> RLS refuses  (for UPDATE: SILENTLY, 0 rows)
--      policy without grant -> 42501, loud
--    So neither file 07 nor file 08 answers "can they write" on its own.
--    This one does.
--
-- READ-ONLY. ONE result set.
with targets(table_name) as (
  values ('payment'), ('payment_allocation'), ('receipt'), ('receipt_allocation'),
         ('ar_invoice'), ('ar_invoice_line'), ('ap_invoice'), ('ap_invoice_line')
),
acl as (
  select cl.relname, coalesce(g.rolname, 'PUBLIC') as grantee, a.privilege_type
  from pg_class cl
  join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  left join pg_roles g on g.oid = a.grantee
  where n.nspname = 'druthion_test'
)
select
  t.table_name,
  (select count(*) from acl
     where relname = t.table_name and grantee in ('authenticated','PUBLIC')
       and privilege_type = 'INSERT') > 0                          as insert_granted,
  (select count(*) from pg_policies
     where schemaname = 'druthion_test' and tablename = t.table_name
       and cmd in ('INSERT','ALL')) > 0                            as insert_policy_exists,
  (select count(*) from acl
     where relname = t.table_name and grantee in ('authenticated','PUBLIC')
       and privilege_type = 'UPDATE') > 0                          as update_granted,
  (select count(*) from pg_policies
     where schemaname = 'druthion_test' and tablename = t.table_name
       and cmd in ('UPDATE','ALL')) > 0                            as update_policy_exists,
  case
    when (select count(*) from acl where relname = t.table_name
            and grantee in ('authenticated','PUBLIC') and privilege_type = 'INSERT') > 0
     and (select count(*) from pg_policies where schemaname = 'druthion_test'
            and tablename = t.table_name and cmd in ('INSERT','ALL')) > 0
      then 'YES -- a privileged authenticated user CAN insert directly'
    when (select count(*) from acl where relname = t.table_name
            and grantee in ('authenticated','PUBLIC') and privilege_type = 'INSERT') = 0
      then 'no -- grant absent, insert raises 42501'
    else 'no -- no INSERT policy, RLS refuses'
  end                                                              as direct_insert_verdict
from targets t
order by t.table_name;

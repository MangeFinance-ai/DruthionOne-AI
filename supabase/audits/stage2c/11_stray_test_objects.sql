-- Stage 2C audit 11 -- anything fixture- or test-shaped that reached the live
-- database, and is therefore reachable through the Data API if the schema is
-- exposed.
--
-- The fixtures in this repo only ever run against a throwaway container, so the
-- expected result is ZERO ROWS. A non-empty result means something was pasted
-- into the SQL Editor that should not have been, and each row needs a decision.
--
-- READ-ONLY. ONE result set.
select 'table' as object_kind, cl.relname as object_name,
       pg_get_userbyid(cl.relowner) as owner, '' as detail
from pg_class cl
join pg_namespace n on n.oid = cl.relnamespace
where n.nspname = 'druthion_test' and cl.relkind in ('r','p','v','m')
  and (cl.relname like 'tmp%' or cl.relname like '%_fixture%' or cl.relname like 'test%'
       or cl.relname like '%_probe%' or cl.relname like '%_scratch%'
       or cl.relname like 'issued%' or cl.relname like '%_bak')
union all
select 'function', p.proname, pg_get_userbyid(p.proowner),
       pg_get_function_identity_arguments(p.oid)
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'druthion_test'
  and (p.proname like 'test%' or p.proname like '%_fixture%' or p.proname like 'tmp%'
       or p.proname like '%_probe%')
union all
-- The restore point is EXPECTED if a lockdown migration has been applied; it is
-- listed so its presence is a deliberate observation rather than a surprise.
select 'bookkeeping', cl.relname, pg_get_userbyid(cl.relowner),
       'expected when an ACL-changing migration is applied'
from pg_class cl
join pg_namespace n on n.oid = cl.relnamespace
where n.nspname = 'druthion_test' and cl.relname = 'acl_restore_point'
order by 1, 2;

-- READ-ONLY. Table-grant gap audit (2026-11-06).
-- A signed-in user gets "permission denied for table X" when a row-level policy ALLOWS an action on X but the
-- table-level GRANT for that action is missing (Postgres checks the grant first, so the policy never runs).
-- This lists every such gap in the wfo, admin and mfin schemas: one row per table and action.
with acts(cmd) as (values ('SELECT'), ('INSERT'), ('UPDATE'), ('DELETE')),
pol as (
  select p.schemaname, p.tablename, a.cmd, string_agg(p.policyname, ', ' order by p.policyname) as policies
  from pg_policies p
  join acts a on p.cmd = a.cmd or p.cmd = 'ALL'
  where p.schemaname in ('wfo', 'admin', 'mfin')
    and p.permissive = 'PERMISSIVE'
    and (p.roles && array['authenticated', 'public']::name[])
  group by 1, 2, 3
)
select pol.schemaname as schema, pol.tablename as table_name, pol.cmd as action, pol.policies as allowed_by_policies,
       c.relrowsecurity as rls_on
from pol
join pg_class c on c.relname = pol.tablename
join pg_namespace n on n.oid = c.relnamespace and n.nspname = pol.schemaname
where not has_table_privilege('authenticated', format('%I.%I', pol.schemaname, pol.tablename), pol.cmd)
order by 1, 2, 3;

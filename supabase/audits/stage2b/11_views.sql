-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 11. VIEWS / MATERIALIZED VIEWS over the invoice tables -- and whether they are
--     WRITABLE.
--
-- An auto-updatable view is a WRITE PATH. Any plan that revokes INSERT/UPDATE on
-- the tables and leaves a writable view over them closes the front door and
-- leaves a window open, so anything found here has to be part of the lockdown.
--
-- `is_insertable_into` is the server's own verdict; `grantees_with_write` says
-- whether a client role can actually reach it.
select n.nspname as schema,
       c.relname as view_name,
       case c.relkind when 'v' then 'view' when 'm' then 'matview' end as kind,
       coalesce((select v.is_insertable_into
                 from information_schema.views v
                 where v.table_schema = n.nspname and v.table_name = c.relname), 'n/a')
         as is_insertable_into,
       coalesce((select string_agg(distinct coalesce(g.rolname,'PUBLIC') || ':' || a.privilege_type, ', ')
                 from aclexplode(c.relacl) a
                 left join pg_roles g on g.oid = a.grantee
                 where a.privilege_type in ('INSERT','UPDATE','DELETE')
                   and coalesce(g.rolname,'PUBLIC') in ('anon','authenticated','PUBLIC')), '')
         as grantees_with_write
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
where c.relkind in ('v','m')
  and n.nspname not in ('pg_catalog','information_schema')
  and (pg_get_viewdef(c.oid) ilike '%ar_invoice%' or pg_get_viewdef(c.oid) ilike '%ap_invoice%')
order by 1, 2;

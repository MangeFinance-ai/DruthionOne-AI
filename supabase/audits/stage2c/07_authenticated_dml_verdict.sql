-- Stage 2C audit 07 -- ⚠️ THE QUESTION THIS WHOLE AUDIT EXISTS TO ANSWER.
--
-- Does `authenticated` hold INSERT / UPDATE / DELETE on the four settlement
-- tables right now? One row per (table, privilege), with the answer split three
-- ways because the three have different remedies:
--
--   DIRECT  -- granted to `authenticated` itself. Revoking from authenticated fixes it.
--   PUBLIC  -- granted to PUBLIC, so EVERY role inherits it. ⚠️ Revoking from
--              `authenticated` does NOTHING here -- measured in the Stage 2B ACL work.
--   none    -- not held.
--
-- The invoice tables are included as the CONTROL: Stage 2B revoked
-- INSERT/UPDATE there, so they should read `none` while the settlement tables
-- read DIRECT. If the invoice rows do not read `none`, Stage 2B is not applied
-- to this database and every other reading here needs re-interpreting.
--
-- READ-ONLY. ONE result set.
with targets(table_name, is_control) as (
  values ('payment', false), ('payment_allocation', false),
         ('receipt', false), ('receipt_allocation', false),
         ('ar_invoice', true), ('ar_invoice_line', true),
         ('ap_invoice', true), ('ap_invoice_line', true)
),
privs(privilege) as (values ('INSERT'), ('UPDATE'), ('DELETE'), ('SELECT')),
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
  case when t.is_control then 'CONTROL (Stage 2B locked)' else 'SETTLEMENT' end as group_label,
  p.privilege,
  case
    when exists (select 1 from acl where relname = t.table_name
                   and grantee = 'authenticated' and privilege_type = p.privilege)
      then 'DIRECT'
    when exists (select 1 from acl where relname = t.table_name
                   and grantee = 'PUBLIC' and privilege_type = p.privilege)
      then 'PUBLIC -- revoking from authenticated will NOT remove this'
    else 'none'
  end                                          as authenticated_holds,
  exists (select 1 from acl where relname = t.table_name
            and grantee = 'service_role' and privilege_type = p.privilege) as service_role_holds,
  exists (select 1 from acl where relname = t.table_name
            and grantee = 'anon' and privilege_type = p.privilege)         as anon_holds
from targets t
cross join privs p
order by t.is_control, t.table_name,
         case p.privilege when 'INSERT' then 1 when 'UPDATE' then 2
                          when 'DELETE' then 3 else 4 end;

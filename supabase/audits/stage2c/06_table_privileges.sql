-- Stage 2C audit 06 -- every table privilege on the eight transaction tables,
-- every grantee, read STRAIGHT OUT OF relacl.
--
-- ⚠️ NOT has_table_privilege(). Stage 2B measured that it answers TRUE through
--    a PUBLIC grant, so it cannot tell "authenticated holds INSERT" from
--    "everyone holds INSERT" -- and the two need completely different fixes.
--    aclexplode names the actual grantee on the actual grant.
--
-- READ-ONLY. ONE result set.
select
  cl.relname                                as table_name,
  coalesce(g.rolname, 'PUBLIC')             as grantee,
  a.privilege_type,
  a.is_grantable,
  coalesce(o.rolname, '?')                  as granted_by
from pg_class cl
join pg_namespace n on n.oid = cl.relnamespace
cross join lateral aclexplode(cl.relacl) a
left join pg_roles g on g.oid = a.grantee
left join pg_roles o on o.oid = a.grantor
where n.nspname = 'druthion_test'
  and cl.relname in (
    'payment','payment_allocation','receipt','receipt_allocation',
    'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
order by cl.relname, coalesce(g.rolname, 'PUBLIC'), a.privilege_type;

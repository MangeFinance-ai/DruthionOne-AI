-- Stage 2B write-contract audit -- Supabase SQL Editor edition.
-- Pure SQL. No psql meta-commands. Exactly ONE result set per file.
-- Read-only: creates nothing, changes nothing, writes no row.
-- Audit semantics are identical to supabase/audits/stage2b_invoice_write_contract_audit.sql.
--
-- 12. CURRENT ACLs -- table level and column level, in one result set.
--
-- This is the BASELINE any lockdown has to be measured against. Two reasons it
-- must be captured BEFORE anything is revoked:
--   * if column-level privileges already exist, a table-level revoke is not the
--     whole picture and a table-level grant would not restore it;
--   * a restore point can only record what it measured first -- the discipline
--     20260913190000 already uses.
--
-- aclexplode(relacl), never information_schema.role_table_grants: that view
-- shows only grants where an enabled role is grantor or grantee, so it can hide
-- exactly the third-party grant that makes a lockdown ineffective.
select 'TABLE' as level,
       c.relname as table_name,
       ''::name  as column_name,
       coalesce(g.rolname, 'PUBLIC') as grantee,
       string_agg(a.privilege_type, ', ' order by a.privilege_type) as privileges
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
cross join lateral aclexplode(c.relacl) a
left join pg_roles g on g.oid = a.grantee
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                    'payment_allocation','receipt_allocation')
group by 1, 2, 3, 4
union all
select 'COLUMN', c.relname, att.attname,
       coalesce(g.rolname, 'PUBLIC'),
       string_agg(a.privilege_type, ', ' order by a.privilege_type)
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_attribute att on att.attrelid = c.oid and att.attnum > 0 and not att.attisdropped
cross join lateral aclexplode(att.attacl) a
left join pg_roles g on g.oid = a.grantee
where n.nspname = 'druthion_test'
  and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                    'payment_allocation','receipt_allocation')
group by 1, 2, 3, 4
order by 2, 1, 3, 4;

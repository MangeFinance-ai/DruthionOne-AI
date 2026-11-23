-- READ-ONLY. C16_DRIFT #20: settles, for each trigger the repository's migrations create and production does not have,
-- whether it was never applied, or applied and later dropped / replaced. One row per trigger.
--   migration_recorded  the creating migration's version is in supabase_migrations.schema_migrations
--   function_exists     its trigger function still exists (dropping only the trigger leaves the function)
--   replacement_present the object that does its job today (see C16_DRIFT #20) exists
--   extra               a fact specific to that trigger
-- Read: recorded = false and function = false → never applied. function = true → applied, trigger later dropped.
select x.trg, x.version as created_by,
       exists (select 1 from supabase_migrations.schema_migrations m where m.version = x.version) as migration_recorded,
       to_regprocedure(x.fn) is not null as function_exists,
       exists (select 1 from pg_trigger t where not t.tgisinternal and t.tgname = x.trg) as trigger_exists,
       case x.trg
         when 'trg_organization_prevent_cycle' then exists (select 1 from pg_trigger t where t.tgname = 'trg_protect_organization_hierarchy')
         when 'trg_auto_provision_admin_for_interface' then exists (select 1 from pg_trigger t where t.tgname = 'trg_sync_global_roles_on_org_application')
         when 'trg_block_obsolete_mfinadmin_assignment' then not exists (select 1 from admin.role r where r.role_code::text = 'MFINADMIN' and r.status)
       end as replacement_present,
       case x.trg
         when 'trg_block_obsolete_mfinadmin_assignment' then
           'MFINADMIN role rows: ' || (select count(*) from admin.role r where r.role_code::text = 'MFINADMIN')
           || '; active MFINADMIN assignments: ' || (select count(*) from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                                                       where r.role_code::text = 'MFINADMIN' and ur.status)
         when 'trg_auto_provision_admin_for_interface' then
           'ON CONFLICT target (role_id, interface_id, privilege_id) unique present: '
           || exists (select 1 from pg_constraint where conname = 'role_interface_privilege_role_interface_privilege_key')
       end as extra
from (values
  ('trg_organization_prevent_cycle',          '20260915120000', 'admin.fn_organization_prevent_cycle()'),
  ('trg_auto_provision_admin_for_interface',  '20260909020000', 'admin.fn_auto_provision_admin_for_interface()'),
  ('trg_block_obsolete_mfinadmin_assignment', '20261007102000', 'admin.fn_block_obsolete_mfinadmin_assignment()')
) as x(trg, version, fn)
order by 1;

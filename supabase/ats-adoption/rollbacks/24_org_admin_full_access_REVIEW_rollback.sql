-- ROLLBACK of file 24 (org admin full access). Run file 26's rollback FIRST if file 26 was applied (its guards would refuse these deletes).
-- Removes exactly what file 24 logged in app_audit.org_admin_access_log: rows it inserted are deleted, rows it repaired are put back as they were,
-- then the triggers, the functions and the log. Rows that existed before file 24 are never touched.
begin;

do $pre$ begin
  if to_regclass('app_audit.org_admin_access_log') is null then raise exception 'ORG_ADMIN_ROLLBACK: the log table is missing (file 24 not applied?). Nothing was changed.'; end if;
  if exists (select 1 from pg_trigger where tgname like 'trg\_org\_admin\_lock\_%' and not tgisinternal) then
    raise exception 'ORG_ADMIN_ROLLBACK: file 26 (the lock) is still installed. Run its rollback first. Nothing was changed.';
  end if;
end $pre$;

drop trigger if exists trg_org_admin_access_on_interface on admin.application_interface;
drop trigger if exists trg_org_admin_access_on_privilege on admin.privilege;
drop trigger if exists trg_org_admin_access_on_application on admin.application;
drop trigger if exists trg_org_admin_access_on_role on admin.role;
drop trigger if exists trg_org_admin_access_on_org_application on admin.organization_application;
drop trigger if exists trg_org_admin_access_on_user_role_ins on admin.user_role;
drop trigger if exists trg_org_admin_access_on_user_role_upd on admin.user_role;
drop trigger if exists trg_org_admin_access_on_user_organization_ins on admin.user_organization;
drop trigger if exists trg_org_admin_access_on_user_organization_upd on admin.user_organization;

-- rows inserted by file 24 (each is deleted by its natural key)
delete from admin.user_role ur using app_audit.org_admin_access_log l
 where l.kind = 'user_role_added' and ur.auth_user_id = (l.key->>'auth_user_id')::uuid and ur.organization_id = (l.key->>'organization_id')::bigint
   and ur.role_id = (l.key->>'role_id')::bigint and ur.interface_id = (l.key->>'interface_id')::bigint;
delete from admin.role_interface_privilege rip using app_audit.org_admin_access_log l
 where l.kind = 'rip_added' and rip.role_id = (l.key->>'role_id')::bigint and rip.interface_id = (l.key->>'interface_id')::bigint and rip.privilege_id = (l.key->>'privilege_id')::bigint;
delete from admin.organization_role o using app_audit.org_admin_access_log l
 where l.kind in ('organization_role_added', 'payroll_admin_org_role_added') and o.organization_id = (l.key->>'organization_id')::bigint and o.role_id = (l.key->>'role_id')::bigint;
delete from admin.role_application ra using app_audit.org_admin_access_log l
 where l.kind = 'role_application_added' and ra.role_id = (l.key->>'role_id')::bigint and ra.application_id = (l.key->>'application_id')::bigint;

-- rows repaired by file 24 go back to their previous state
update admin.user_role ur set status = (l.prev->>'status')::boolean from app_audit.org_admin_access_log l
 where l.kind = 'user_role_reactivated' and ur.auth_user_id = (l.key->>'auth_user_id')::uuid and ur.organization_id = (l.key->>'organization_id')::bigint
   and ur.role_id = (l.key->>'role_id')::bigint and ur.interface_id = (l.key->>'interface_id')::bigint;
update admin.role_interface_privilege rip set effect = l.prev->>'effect', status = (l.prev->>'status')::boolean from app_audit.org_admin_access_log l
 where l.kind = 'rip_repaired' and rip.role_id = (l.key->>'role_id')::bigint and rip.interface_id = (l.key->>'interface_id')::bigint and rip.privilege_id = (l.key->>'privilege_id')::bigint;
update admin.organization_role o set status = (l.prev->>'status')::boolean from app_audit.org_admin_access_log l
 where l.kind = 'organization_role_repaired' and o.organization_id = (l.key->>'organization_id')::bigint and o.role_id = (l.key->>'role_id')::bigint;
update admin.role_application ra set status = (l.prev->>'status')::boolean from app_audit.org_admin_access_log l
 where l.kind = 'role_application_repaired' and ra.role_id = (l.key->>'role_id')::bigint and ra.application_id = (l.key->>'application_id')::bigint;
update admin.role r set org_assignable = (l.prev->>'org_assignable')::boolean from app_audit.org_admin_access_log l
 where l.kind = 'payroll_admin_org_assignable' and r.role_id = (l.key->>'role_id')::bigint;

drop function if exists admin.fn_org_admin_trg_interface(), admin.fn_org_admin_trg_privilege(), admin.fn_org_admin_trg_application(), admin.fn_org_admin_trg_role(),
  admin.fn_org_admin_trg_org_application(), admin.fn_org_admin_trg_user_role(), admin.fn_org_admin_trg_user_organization();
drop function if exists admin.fn_org_admin_apply_soft(bigint, bigint, bigint, bigint);
drop function if exists admin.fn_org_admin_apply(bigint, bigint, bigint, bigint);
drop function if exists admin.fn_org_admin_who(bigint, bigint);
drop function if exists admin.fn_org_admin_active_admins(bigint);
drop function if exists admin.fn_org_admin_target_grants(bigint, bigint, bigint);
drop function if exists admin.fn_org_admin_covered_interfaces(bigint);
drop function if exists admin.fn_org_admin_is_protected_code(text, bigint);
drop function if exists admin.fn_org_admin_protected_roles();
drop function if exists admin.fn_org_admin_privilege_ids();
drop function if exists admin.fn_full_access_expansion_codes();
drop function if exists admin.fn_org_admin_excluded_interfaces();
drop function if exists admin.fn_org_admin_excluded_role_codes();
drop table app_audit.org_admin_access_log;

delete from supabase_migrations.schema_migrations where version = '20261031100000';

do $post$ begin
  if exists (select 1 from pg_trigger where tgname like 'trg\_org\_admin\_access\_on\_%' and not tgisinternal) then raise exception 'ORG_ADMIN_ROLLBACK: a trigger is still installed. Rolling back.'; end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname like 'fn\_org\_admin\_%') then raise exception 'ORG_ADMIN_ROLLBACK: a function is still installed. Rolling back.'; end if;
end $post$;

notify pgrst, 'reload schema';
commit;

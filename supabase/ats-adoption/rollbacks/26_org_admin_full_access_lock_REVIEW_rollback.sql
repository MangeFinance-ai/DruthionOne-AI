-- ROLLBACK of file 26 (the lock). Removes the six deferred guards and their functions. Changes no data. File 24's automation stays.
begin;
drop trigger if exists trg_org_admin_lock_grant on admin.role_interface_privilege;
drop trigger if exists trg_org_admin_lock_role on admin.role;
drop trigger if exists trg_org_admin_lock_application on admin.application;
drop trigger if exists trg_org_admin_lock_role_application on admin.role_application;
drop trigger if exists trg_org_admin_lock_org_role on admin.organization_role;
drop trigger if exists trg_org_admin_lock_user_role on admin.user_role;
drop function if exists admin.fn_org_admin_lock_trg_grant(), admin.fn_org_admin_lock_trg_role(), admin.fn_org_admin_lock_trg_application(),
  admin.fn_org_admin_lock_trg_role_application(), admin.fn_org_admin_lock_trg_org_role(), admin.fn_org_admin_lock_trg_user_role();
drop function if exists admin.fn_org_admin_lock_check_grant(bigint, bigint, bigint), admin.fn_org_admin_lock_check_role(bigint, text, bigint, bigint),
  admin.fn_org_admin_lock_check_application(bigint, text), admin.fn_org_admin_lock_check_role_application(bigint, bigint),
  admin.fn_org_admin_lock_check_org_role(bigint, bigint), admin.fn_org_admin_lock_check_user_role(uuid, bigint, bigint, bigint), admin.fn_org_admin_lock_fail(text);
delete from supabase_migrations.schema_migrations where version = '20261031110000';
do $post$ begin
  if exists (select 1 from pg_trigger where tgname like 'trg\_org\_admin\_lock\_%' and not tgisinternal) then raise exception 'ORG_ADMIN_LOCK_ROLLBACK: a guard is still installed. Rolling back.'; end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname like 'fn\_org\_admin\_lock\_%') then raise exception 'ORG_ADMIN_LOCK_ROLLBACK: a lock function is still installed. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;

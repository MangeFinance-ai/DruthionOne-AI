-- Rollback for 20261009140000: removes the two triggers and three functions, and deletes ONLY the organization_role rows the sync created that are still untouched (status true, updated_at = created_at). Rows an
-- administrator has since changed are left. Then drops the log table.
begin;
do $pre$ begin if to_regclass('app_audit.global_role_enablement_log') is null then raise exception 'ROLLBACK PRECONDITION: log table missing. Nothing was changed.'; end if; end $pre$;
drop trigger if exists trg_sync_global_roles_on_org_application on admin.organization_application;
drop trigger if exists trg_sync_global_role_enablement on admin.role;
drop function if exists admin.fn_trg_sync_global_roles_for_application();
drop function if exists admin.fn_trg_sync_global_role();
drop function if exists admin.fn_sync_global_role_enablement(bigint);
delete from admin.organization_role o using app_audit.global_role_enablement_log l where o.organization_role_id = l.organization_role_id and o.status and o.updated_at = o.created_at;
drop table app_audit.global_role_enablement_log;
notify pgrst, 'reload schema';
commit;

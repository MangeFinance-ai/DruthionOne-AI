-- Rollback for 20261007120000_current_identity_and_access.sql. Pure addition.
begin;
drop function if exists admin.fn_current_identity_and_access(bigint);
drop function if exists admin.fn_principal_can_access_organization(uuid, bigint);
drop function if exists admin.fn_employee_status_permits_access(text);
drop function if exists admin.fn_global_admin_principal(uuid);
drop function if exists admin.fn_auth_account_usable(uuid);
commit;
notify pgrst, 'reload schema';

-- Rollback for 20260926140000_platform_root_org_picker_scope.sql
--
-- ⚠️ Drops admin.fn_platform_root_organization_picker(). If organization-context.service.ts's
--    getAllActiveOrganizationsForAdmin() has been switched to call it (see that migration's
--    paired frontend change), that call starts failing with "function does not exist" until the
--    frontend is reverted too -- roll back both together, not this file alone.

begin;

set local check_function_bodies = off;

drop function if exists admin.fn_platform_root_organization_picker();

do $$
begin
  raise warning 'fn_platform_root_organization_picker dropped -- any caller still referencing it will fail.';
end $$;

commit;

notify pgrst, 'reload schema';

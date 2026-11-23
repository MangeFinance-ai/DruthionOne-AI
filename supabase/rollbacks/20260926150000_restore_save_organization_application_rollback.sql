-- Rollback for 20260926150000_restore_save_organization_application.sql
--
-- ⚠️ Drops admin.fn_save_organization_application. The Provision Application screen
--    (src/features/organization-applications/services/organization-application.service.ts,
--    saveOrganizationApplication) starts failing again with "Unable to save organization
--    application" the moment this runs -- restores exactly the gap this migration closed, not a
--    prior working state (none existed live before it).

begin;

set local check_function_bodies = off;

drop function if exists admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb);

do $$
begin
  raise warning 'admin.fn_save_organization_application dropped -- Provision Application will fail again.';
end $$;

commit;

notify pgrst, 'reload schema';

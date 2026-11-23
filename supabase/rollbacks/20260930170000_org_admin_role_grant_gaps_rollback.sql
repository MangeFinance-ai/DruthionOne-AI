-- Rollback for 20260930170000_org_admin_role_grant_gaps.sql
begin;

delete from admin.role_interface_privilege
where role_id = 13
  and interface_id in (
    select interface_id from admin.application_interface
    where interface_code = any(array['ROLES', 'ORGANIZATION_APPLICATIONS', 'LOCATIONS', 'THEMES', 'ORGANIZATION_THEME_SETTINGS', 'COUNTRIES', 'STATES', 'CITIES'])
  );

commit;

notify pgrst, 'reload schema';

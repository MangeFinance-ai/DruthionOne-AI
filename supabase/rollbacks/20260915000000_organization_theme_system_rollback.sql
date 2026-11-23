-- Rollback for 20260915000000_organization_theme_system.sql
--
-- Both tables were created by the forward migration (not pre-existing), so
-- rollback is a straight drop -- DROP TABLE cascades its own policies,
-- triggers and indexes. Also removes the two trigger functions, the hex
-- color domain, the Appearance interface, and its role grant. Nothing this
-- migration didn't create is touched.
--
-- Idempotent: re-running after a successful rollback is a no-op.
--
--   supabase db query --linked -f 20260915000000_organization_theme_system_rollback.sql

begin;

delete from admin.role_interface_privilege
where interface_id in (
  select interface_id from admin.application_interface where interface_code = 'ORGANIZATION_THEME_SETTINGS'
);

delete from admin.application_interface where interface_code = 'ORGANIZATION_THEME_SETTINGS';

drop table if exists admin.organization_theme_settings;
drop table if exists admin.themes;

drop function if exists admin.fn_stamp_theme_audit();
drop function if exists admin.fn_stamp_org_theme_settings_audit();

drop domain if exists admin.hex_color;

notify pgrst, 'reload schema';

commit;

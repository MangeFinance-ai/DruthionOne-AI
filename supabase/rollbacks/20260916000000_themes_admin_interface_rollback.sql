-- Rollback for 20260916000000_themes_admin_interface.sql
--
-- Drops exactly what the forward migration added: the five admin-tier
-- policies, the DELETE grant, the fallback-protection trigger and its
-- function, the THEMES interface (and its role_interface_privilege rows),
-- and the three theme-specific privilege catalog rows. Never touches
-- ORGANIZATION_THEME_SETTINGS or the policies 20260915000000 created --
-- those are a different migration's to roll back.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

drop trigger if exists trg_protect_fallback_theme on admin.themes;
drop function if exists admin.fn_protect_fallback_theme();

drop policy if exists themes_admin_select on admin.themes;
drop policy if exists themes_admin_insert on admin.themes;
drop policy if exists themes_admin_update on admin.themes;
drop policy if exists themes_admin_delete on admin.themes;
drop policy if exists org_theme_settings_admin_select on admin.organization_theme_settings;
drop policy if exists org_theme_settings_admin_insert on admin.organization_theme_settings;
drop policy if exists org_theme_settings_admin_update on admin.organization_theme_settings;

revoke delete on admin.themes from authenticated;

delete from admin.role_interface_privilege
where interface_id in (select interface_id from admin.application_interface where interface_code = 'THEMES');

delete from admin.application_interface where interface_code = 'THEMES';

delete from admin.privilege where privilege_code in ('ASSIGN_THEME', 'ACTIVATE_THEME', 'MANAGE_SYSTEM_THEMES');

notify pgrst, 'reload schema';

commit;

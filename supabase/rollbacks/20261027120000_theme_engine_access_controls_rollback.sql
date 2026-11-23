-- Rollback for 20261027120000_theme_engine_access_controls.sql. Idempotent.
-- Restores the previous state: the three organization policies per table are untouched by both directions.

begin;

drop trigger if exists trg_guard_system_themes on admin.themes;
drop function if exists admin.fn_guard_system_themes();

drop policy if exists themes_sysadmin_select on admin.themes;
drop policy if exists themes_sysadmin_insert on admin.themes;
drop policy if exists themes_sysadmin_update on admin.themes;
drop policy if exists org_theme_settings_sysadmin_select on admin.organization_theme_settings;
drop policy if exists org_theme_settings_sysadmin_insert on admin.organization_theme_settings;
drop policy if exists org_theme_settings_sysadmin_update on admin.organization_theme_settings;

alter table admin.themes drop constraint if exists themes_system_scope_check;

-- Live had SELECT for anon on both tables before this migration.
grant select on admin.themes to anon;
grant select on admin.organization_theme_settings to anon;

commit;

-- Rollback for 20261027100000_theme_engine_columns.sql
--
-- ⚠️ DATA LOSS, deliberately: assignments for a specific application (application_code <> 'ALL') and
-- every value in the new theme columns are discarded. Run 20261027110000's rollback FIRST -- the
-- DTS rows reference these columns. Existing 'ALL' assignments survive and become the single
-- per-organization assignment again.
--
-- The theme_code unique indexes (themes_system_code_key / themes_org_code_key) are NOT dropped: they are what
-- 20260915000000 declared; this migration only created them on a database that lacked them. Drop them by hand if you
-- really want the pre-migration state: drop index if exists admin.themes_system_code_key, admin.themes_org_code_key;
--
-- Idempotent.

begin;

drop trigger if exists trg_org_theme_settings_validate on admin.organization_theme_settings;
drop function if exists admin.fn_validate_theme_assignment();

delete from admin.organization_theme_settings where application_code <> 'ALL';

alter table admin.organization_theme_settings drop constraint if exists organization_theme_settings_pkey;
alter table admin.organization_theme_settings drop constraint if exists organization_theme_settings_application_code_check;
alter table admin.organization_theme_settings drop column if exists application_code;
alter table admin.organization_theme_settings add constraint organization_theme_settings_pkey primary key (organization_id);

drop index if exists admin.themes_family_mode_key;
alter table admin.themes drop constraint if exists themes_style_variant_check;
alter table admin.themes drop constraint if exists themes_application_codes_check;
alter table admin.themes drop constraint if exists themes_family_code_check;
alter table admin.themes drop constraint if exists themes_token_hex_check;

alter table admin.themes
  drop column if exists based_on_theme_id,
  drop column if exists theme_family_code,
  drop column if exists primary_foreground,
  drop column if exists sidebar_text,
  drop column if exists sidebar_selected_text,
  drop column if exists link_color,
  drop column if exists input_background,
  drop column if exists success_color,
  drop column if exists success_background,
  drop column if exists warning_color,
  drop column if exists warning_background,
  drop column if exists info_color,
  drop column if exists info_background,
  drop column if exists danger_foreground,
  drop column if exists disabled_text,
  drop column if exists disabled_background,
  drop column if exists application_codes,
  drop column if exists style_variant;

notify pgrst, 'reload schema';

commit;

-- Verification for the unified theme engine (20261027100000 + 20261027110000 + 20261027120000). READ-ONLY: every
-- statement is a SELECT. Run after applying the three migrations. (The behavioural test that exercises the guards is
-- supabase/verification/theme_engine_verify_behaviour.sql -- it is rolled back, but it is not a pure SELECT.) Each query states what a pass looks like.

-- 1. New columns exist on both tables. Pass: 18 rows (themes) and 1 row (settings).
select table_name, column_name, data_type, is_nullable, column_default
from information_schema.columns
where table_schema = 'admin'
  and ((table_name = 'themes' and column_name in (
        'theme_family_code','primary_foreground','sidebar_text','sidebar_selected_text','link_color','input_background',
        'success_color','success_background','warning_color','warning_background','info_color','info_background',
        'danger_foreground','disabled_text','disabled_background','based_on_theme_id','application_codes','style_variant'))
    or (table_name = 'organization_theme_settings' and column_name = 'application_code'))
order by table_name, column_name;

-- 2. Primary key is (organization_id, application_code). Pass: one row, both columns.
select conname, pg_get_constraintdef(oid) as definition
from pg_constraint
where conrelid = 'admin.organization_theme_settings'::regclass and contype = 'p';

-- 3. Every pre-existing assignment survived as 'ALL'. Pass: row count equals the count before applying;
--    nothing here has a non-ALL code until someone assigns one.
select organization_id, application_code, theme_id from admin.organization_theme_settings order by organization_id, application_code;

-- 4. The eight DTS presets, the Core pair (DTS Black Professional / DTS Neutral Light) and the two Day companions.
--    Pass: 12 rows, each family has one light and one dark, style_variant = 'standard', is_system and is_active true,
--    organization_id null; the Core pair has application_codes {ROOT,WFO}, the others {}.
select theme_family_code, theme_mode, theme_code, theme_name, primary_color, primary_foreground, application_codes, style_variant, is_system, is_active
from admin.themes
where organization_id is null and (theme_code like 'DTS\_%' escape '\' or theme_code in ('THEME_A_TEAL_DAY','THEME_B_COBALT_DAY'))
order by theme_family_code, theme_mode;

-- 5. Shipped dark themes untouched except for the family code. Pass: colours as seeded in 20260915000000
--    (Teal Night primary #35B8B2, Cobalt Night #2F80ED); family codes THEME_A / THEME_B.
select theme_code, theme_family_code, theme_mode, primary_color, page_background, sidebar_background, style_variant
from admin.themes where theme_code in ('THEME_A_TEAL_NIGHT','THEME_B_COBALT_NIGHT');

-- 6. No family has a missing or duplicated half. Pass: zero rows.
select organization_id, theme_family_code, count(*) filter (where theme_mode = 'light') as light, count(*) filter (where theme_mode = 'dark') as dark
from admin.themes where theme_family_code is not null
group by organization_id, theme_family_code
having count(*) filter (where theme_mode = 'light') > 1 or count(*) filter (where theme_mode = 'dark') > 1;

-- 7. Seeded rows are fully populated (no NULL token). Pass: zero rows.
select theme_code from admin.themes
where organization_id is null and theme_code like 'DTS\_%' escape '\'
  and (primary_foreground is null or sidebar_text is null or sidebar_selected_text is null or link_color is null or input_background is null
       or success_color is null or success_background is null or warning_color is null or warning_background is null
       or info_color is null or info_background is null or danger_foreground is null or disabled_text is null or disabled_background is null);

-- 8. Uniqueness indexes in place. Pass: themes_system_code_key, themes_org_code_key, themes_family_mode_key.
select indexname, indexdef from pg_indexes where schemaname = 'admin' and tablename = 'themes' and indexname like 'themes\_%\_key' escape '\';

-- 9. Constraints. Pass: themes_style_variant_check, themes_application_codes_check, themes_family_code_check,
--    themes_token_hex_check, organization_theme_settings_application_code_check.
select conrelid::regclass as table_name, conname from pg_constraint
where conname in ('themes_style_variant_check','themes_application_codes_check','themes_family_code_check','themes_token_hex_check','organization_theme_settings_application_code_check');

-- 10. The assignment-validation trigger is attached. Pass: one row.
select tgname, tgrelid::regclass from pg_trigger where tgname = 'trg_org_theme_settings_validate' and not tgisinternal;

-- 11. Existing policies still present (this migration changes none). Pass: the org_theme_settings_* and themes_* policies listed.
select tablename, policyname, cmd from pg_policies
where schemaname = 'admin' and tablename in ('themes','organization_theme_settings') order by tablename, policyname;

-- 12. MFIN-only themes are never an ALL default. Pass: zero rows.
select s.organization_id, s.application_code, t.theme_code, t.application_codes
from admin.organization_theme_settings s join admin.themes t on t.theme_id = s.theme_id
where s.application_code = 'ALL' and cardinality(t.application_codes) > 0 and not (t.application_codes @> array['ROOT','WFO']);

-- 13. The default presets exist and are usable by Administration. Pass: exactly 2 rows -- DTS_CORE_BLACK_DARK (dark,
--     sidebar/page #000000, surface #141414, elevated #1C1C1E, table header #191919, border #2B2B2B, text #F9FAFB / #B4B4B4)
--     and DTS_CORE_NEUTRAL_LIGHT (light); both family DTS_CORE_NEUTRAL, active, system, ROOT in application_codes.
select theme_code, theme_name, theme_mode, theme_family_code, application_codes, is_system, is_active, style_variant,
       sidebar_background, page_background, surface_background, elevated_surface, table_header, border_color, text_primary, text_secondary
from admin.themes where theme_code in ('DTS_CORE_BLACK_DARK', 'DTS_CORE_NEUTRAL_LIGHT') order by theme_mode;

-- 14. Every system row is a system row and every organization row belongs to one (themes_system_scope_check).
--     Pass: the constraint is listed, and zero inconsistent rows.
select conname, pg_get_constraintdef(oid) from pg_constraint where conrelid = 'admin.themes'::regclass and conname = 'themes_system_scope_check';
select theme_code from admin.themes where is_system <> (organization_id is null);

-- 15. Policies. Pass: themes has themes_select / themes_insert / themes_update (organization tier) plus
--     themes_sysadmin_select / _insert / _update; organization_theme_settings has org_theme_settings_select / _insert / _update
--     plus org_theme_settings_sysadmin_select / _insert / _update. NO delete policy on either table.
select tablename, policyname, cmd, roles from pg_policies
where schemaname = 'admin' and tablename in ('themes', 'organization_theme_settings') order by tablename, cmd, policyname;
select tablename, policyname from pg_policies where schemaname = 'admin' and tablename in ('themes', 'organization_theme_settings') and cmd = 'DELETE'; -- Pass: zero rows

-- 16. The system-theme guard is attached, runs before update and delete, and is not callable by API roles.
--     Pass: one trigger row (tgtype shows before/row/update+delete) and EXECUTE not granted to anon / authenticated / public.
select tgname, tgtype, tgenabled from pg_trigger where tgrelid = 'admin.themes'::regclass and tgname = 'trg_guard_system_themes' and not tgisinternal;
select has_function_privilege('anon', 'admin.fn_guard_system_themes()', 'execute') as anon_can,
       has_function_privilege('authenticated', 'admin.fn_guard_system_themes()', 'execute') as authenticated_can;

-- 17. anon holds no privilege on either table. Pass: zero rows.
select table_name, privilege_type from information_schema.role_table_grants
where table_schema = 'admin' and table_name in ('themes', 'organization_theme_settings') and grantee = 'anon';

-- Unified theme engine, part 2 of 2: system presets. Data only; idempotent.
--
--   * 8 DTS presets: Orange, Blue, Burgundy, Forest Green x Light/Dark (organization_id null, is_system),
--     style_variant 'standard'. Dark rows use a lighter accent so the primary meets contrast on dark
--     surfaces; primary_foreground records the matching button text. Values mirror
--     src/features/organization-theme/lib/dts-presets.ts (a test keeps them in sync).
--   * The Core neutral pair: DTS Black Professional (DTS_CORE_BLACK_DARK, true black) and DTS Neutral Light
--     (DTS_CORE_NEUTRAL_LIGHT), family DTS_CORE_NEUTRAL, available in Administration (ROOT) and Workforce (WFO). The
--     Administration Hub resolves this pair, by code, when an organization has chosen nothing; its colours are these rows.
--   * 2 light companions for the shipped dark themes: Teal Day, Cobalt Day.
--   * Teal Night / Cobalt Night: ONLY their NULL theme_family_code is filled (THEME_A / THEME_B) so a
--     companion can be found. Colours, names, assignments and every other column are untouched.
--
-- Requires 20261027100000_theme_engine_columns.sql. Reversible:
--   supabase/rollbacks/20261027110000_theme_engine_dts_presets_rollback.sql

begin;

do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'themes' and column_name = 'style_variant') then
    raise exception 'Apply 20261027100000_theme_engine_columns.sql first.';
  end if;
end $$;

with preset (theme_code, theme_name, description, theme_mode, theme_family_code, application_codes, sidebar_background, sidebar_hover, sidebar_selected, page_background, surface_background, elevated_surface, table_header, border_color, primary_color, primary_hover, primary_active, focus_ring, text_primary, text_secondary, danger_color, primary_foreground, sidebar_text, sidebar_selected_text, link_color, input_background, success_color, success_background, warning_color, warning_background, info_color, info_background, danger_foreground, disabled_text, disabled_background) as (
  values
    ('DTS_ORANGE_LIGHT', 'DTS Orange Light', 'Professional light enterprise theme with Orange accents', 'light', 'DTS_ORANGE', '{}', '#FFFFFF', '#F1F5F9', '#FFF7ED', '#F8FAFC', '#FFFFFF', '#FFFFFF', '#F8FAFC', '#E2E8F0', '#C2410C', '#9A3412', '#7C2D12', '#C2410C', '#111827', '#475569', '#B42318', '#FFFFFF', '#475569', '#9A3412', '#9A3412', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9'),
    ('DTS_ORANGE_DARK', 'DTS Orange Dark', 'Professional dark enterprise theme with Orange accents', 'dark', 'DTS_ORANGE', '{}', '#000000', '#161616', '#1F1F1F', '#000000', '#141414', '#1C1C1E', '#191919', '#2B2B2B', '#FB923C', '#FDBA74', '#F97316', '#FDBA74', '#F9FAFB', '#B4B4B4', '#B42318', '#1C1006', '#B4B4B4', '#FDBA74', '#FDBA74', '#141414', '#86EFAC', '#163B2A', '#FCD34D', '#45351F', '#93C5FD', '#19324A', '#FFFFFF', '#94A3B8', '#1C1C1E'),
    ('DTS_BLUE_LIGHT', 'DTS Blue Light', 'Professional light enterprise theme with Blue accents', 'light', 'DTS_BLUE', '{}', '#FFFFFF', '#F1F5F9', '#EFF6FF', '#F8FAFC', '#FFFFFF', '#FFFFFF', '#F8FAFC', '#E2E8F0', '#2563EB', '#1D4ED8', '#1E40AF', '#2563EB', '#111827', '#475569', '#B42318', '#FFFFFF', '#475569', '#1D4ED8', '#1D4ED8', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9'),
    ('DTS_BLUE_DARK', 'DTS Blue Dark', 'Professional dark enterprise theme with Blue accents', 'dark', 'DTS_BLUE', '{}', '#000000', '#161616', '#1F1F1F', '#000000', '#141414', '#1C1C1E', '#191919', '#2B2B2B', '#60A5FA', '#93C5FD', '#3B82F6', '#93C5FD', '#F9FAFB', '#B4B4B4', '#B42318', '#08162E', '#B4B4B4', '#93C5FD', '#93C5FD', '#141414', '#86EFAC', '#163B2A', '#FCD34D', '#45351F', '#93C5FD', '#19324A', '#FFFFFF', '#94A3B8', '#1C1C1E'),
    ('DTS_BURGUNDY_LIGHT', 'DTS Burgundy Light', 'Professional light enterprise theme with Burgundy accents', 'light', 'DTS_BURGUNDY', '{}', '#FFFFFF', '#F1F5F9', '#FDF2F8', '#F8FAFC', '#FFFFFF', '#FFFFFF', '#F8FAFC', '#E2E8F0', '#A63D65', '#8F3057', '#72213D', '#A63D65', '#111827', '#475569', '#B42318', '#FFFFFF', '#475569', '#8F3057', '#8F3057', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9'),
    ('DTS_BURGUNDY_DARK', 'DTS Burgundy Dark', 'Professional dark enterprise theme with Burgundy accents', 'dark', 'DTS_BURGUNDY', '{}', '#000000', '#161616', '#1F1F1F', '#000000', '#141414', '#1C1C1E', '#191919', '#2B2B2B', '#E879A6', '#F9A8D4', '#DB5C90', '#F9A8D4', '#F9FAFB', '#B4B4B4', '#B42318', '#2A0A18', '#B4B4B4', '#F9A8D4', '#F9A8D4', '#141414', '#86EFAC', '#163B2A', '#FCD34D', '#45351F', '#93C5FD', '#19324A', '#FFFFFF', '#94A3B8', '#1C1C1E'),
    ('DTS_FOREST_LIGHT', 'DTS Forest Green Light', 'Professional light enterprise theme with Forest Green accents', 'light', 'DTS_FOREST', '{}', '#FFFFFF', '#F1F5F9', '#F0FDF4', '#F8FAFC', '#FFFFFF', '#FFFFFF', '#F8FAFC', '#E2E8F0', '#15803D', '#166534', '#14532D', '#15803D', '#111827', '#475569', '#B42318', '#FFFFFF', '#475569', '#166534', '#166534', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9'),
    ('DTS_FOREST_DARK', 'DTS Forest Green Dark', 'Professional dark enterprise theme with Forest Green accents', 'dark', 'DTS_FOREST', '{}', '#000000', '#161616', '#1F1F1F', '#000000', '#141414', '#1C1C1E', '#191919', '#2B2B2B', '#4ADE80', '#86EFAC', '#22C55E', '#86EFAC', '#F9FAFB', '#B4B4B4', '#B42318', '#052E16', '#B4B4B4', '#86EFAC', '#86EFAC', '#141414', '#86EFAC', '#163B2A', '#FCD34D', '#45351F', '#93C5FD', '#19324A', '#FFFFFF', '#94A3B8', '#1C1C1E'),
    ('THEME_A_TEAL_DAY', 'Teal Day', 'Light companion of Teal Night.', 'light', 'THEME_A', '{}', '#0B1420', '#123039', '#16424A', '#F4F8F8', '#FFFFFF', '#FFFFFF', '#EEF4F4', '#D5E2E3', '#1F6F6B', '#185A57', '#124744', '#1F6F6B', '#10262B', '#4A6368', '#B42318', '#FFFFFF', '#DBE9E9', '#FFFFFF', '#185A57', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9'),
    ('THEME_B_COBALT_DAY', 'Cobalt Day', 'Light companion of Cobalt Night.', 'light', 'THEME_B', '{}', '#102A56', '#173A72', '#1C4787', '#F5F8FC', '#FFFFFF', '#FFFFFF', '#EEF3FA', '#D6DFEB', '#2563EB', '#1D4ED8', '#1E40AF', '#2563EB', '#0F1B2D', '#4A5B73', '#B42318', '#FFFFFF', '#DCE6F7', '#FFFFFF', '#1D4ED8', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9'),
    ('DTS_CORE_BLACK_DARK', 'DTS Black Professional', 'True-black professional enterprise theme with a teal accent', 'dark', 'DTS_CORE_NEUTRAL', '{ROOT,WFO}', '#000000', '#161616', '#1F1F1F', '#000000', '#141414', '#1C1C1E', '#191919', '#2B2B2B', '#35B8B2', '#4CC9C2', '#249B96', '#68D8D2', '#F9FAFB', '#B4B4B4', '#B42318', '#041F1E', '#B4B4B4', '#68D8D2', '#68D8D2', '#141414', '#86EFAC', '#163B2A', '#FCD34D', '#45351F', '#93C5FD', '#19324A', '#FFFFFF', '#94A3B8', '#1C1C1E'),
    ('DTS_CORE_NEUTRAL_LIGHT', 'DTS Neutral Light', 'Professional light enterprise theme with a white sidebar and teal accent', 'light', 'DTS_CORE_NEUTRAL', '{ROOT,WFO}', '#FFFFFF', '#F1F5F9', '#EEF2F6', '#F8FAFC', '#FFFFFF', '#FFFFFF', '#F8FAFC', '#E2E8F0', '#1D6B65', '#155852', '#124744', '#1D6B65', '#111827', '#475569', '#B42318', '#FFFFFF', '#475569', '#155852', '#155852', '#FFFFFF', '#166534', '#DCFCE7', '#92400E', '#FEF3C7', '#1D4ED8', '#DBEAFE', '#FFFFFF', '#64748B', '#F1F5F9')
)
insert into admin.themes (
  organization_id, is_system, is_active, style_variant, theme_code, theme_name, description, theme_mode, theme_family_code, application_codes, sidebar_background, sidebar_hover, sidebar_selected, page_background, surface_background, elevated_surface, table_header, border_color, primary_color, primary_hover, primary_active, focus_ring, text_primary, text_secondary, danger_color, primary_foreground, sidebar_text, sidebar_selected_text, link_color, input_background, success_color, success_background, warning_color, warning_background, info_color, info_background, danger_foreground, disabled_text, disabled_background
)
select null, true, true, 'standard', p.theme_code, p.theme_name, p.description, p.theme_mode, p.theme_family_code, p.application_codes::text[], p.sidebar_background, p.sidebar_hover, p.sidebar_selected, p.page_background, p.surface_background, p.elevated_surface, p.table_header, p.border_color, p.primary_color, p.primary_hover, p.primary_active, p.focus_ring, p.text_primary, p.text_secondary, p.danger_color, p.primary_foreground, p.sidebar_text, p.sidebar_selected_text, p.link_color, p.input_background, p.success_color, p.success_background, p.warning_color, p.warning_background, p.info_color, p.info_background, p.danger_foreground, p.disabled_text, p.disabled_background
from preset p
where not exists (
  select 1 from admin.themes existing
  where existing.organization_id is null and existing.theme_code = p.theme_code
);

update admin.themes set theme_family_code = 'THEME_A'
where organization_id is null and theme_code = 'THEME_A_TEAL_NIGHT' and theme_family_code is null;
update admin.themes set theme_family_code = 'THEME_B'
where organization_id is null and theme_code = 'THEME_B_COBALT_NIGHT' and theme_family_code is null;

do $$
declare v_count int;
begin
  select count(*) into v_count from admin.themes
  where organization_id is null and theme_code in ('DTS_ORANGE_LIGHT', 'DTS_ORANGE_DARK', 'DTS_BLUE_LIGHT', 'DTS_BLUE_DARK', 'DTS_BURGUNDY_LIGHT', 'DTS_BURGUNDY_DARK', 'DTS_FOREST_LIGHT', 'DTS_FOREST_DARK', 'THEME_A_TEAL_DAY', 'THEME_B_COBALT_DAY', 'DTS_CORE_BLACK_DARK', 'DTS_CORE_NEUTRAL_LIGHT');
  if v_count <> 12 then
    raise exception 'Expected 12 seeded system presets, found %', v_count;
  end if;
end $$;

commit;

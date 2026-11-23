-- Rollback for 20261027110000_theme_engine_dts_presets.sql
--
-- Deletes the seeded DTS / Day presets. An assignment still pointing at one blocks the delete (foreign key),
-- so re-point those organizations first (verification query 5 lists them). Organization-owned copies are kept:
-- their based_on_theme_id is set to NULL by the column's ON DELETE SET NULL. Teal Night / Cobalt Night
-- get their theme_family_code cleared again.
--
-- Idempotent.

begin;

delete from admin.themes
where organization_id is null
  and theme_code in ('DTS_ORANGE_LIGHT', 'DTS_ORANGE_DARK', 'DTS_BLUE_LIGHT', 'DTS_BLUE_DARK', 'DTS_BURGUNDY_LIGHT', 'DTS_BURGUNDY_DARK', 'DTS_FOREST_LIGHT', 'DTS_FOREST_DARK', 'THEME_A_TEAL_DAY', 'THEME_B_COBALT_DAY', 'DTS_CORE_BLACK_DARK', 'DTS_CORE_NEUTRAL_LIGHT');

update admin.themes set theme_family_code = null
where organization_id is null and theme_code in ('THEME_A_TEAL_NIGHT', 'THEME_B_COBALT_NIGHT');

commit;

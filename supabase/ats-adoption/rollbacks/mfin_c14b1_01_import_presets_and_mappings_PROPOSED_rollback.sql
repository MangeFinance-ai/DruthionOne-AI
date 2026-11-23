-- Rollback for mfin_c14b1_01_import_presets_and_mappings_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY ORGANIZATION HAS A SAVED MAPPING (active or deleted). Those are users' configuration
-- and their history; dropping them is not this file's decision. Nothing is changed.
-- ⚠️ REFUSES WHILE ANY PRESET OTHER THAN THE SIX GENERIC_CSV ONES EXISTS: roll C14b-1s (seeded presets) back first.
--
-- Removes exactly what C14b-1 added: the five RPCs, the helpers and trigger functions, the two tables (and with
-- them the six GENERIC_CSV presets). No existing object was changed by C14b-1, so nothing else is restored.
begin;

do $$
declare v_mappings bigint; v_presets bigint;
begin
  if to_regclass('mfin.import_mapping') is null or to_regclass('mfin.import_preset') is null then
    raise exception 'C14b-1 rollback refused: its tables are not there; C14b-1 does not look applied. Nothing was changed.';
  end if;
  execute 'select count(*) from mfin.import_mapping' into v_mappings;
  if v_mappings > 0 then
    raise exception 'C14b-1 rollback refused: mfin.import_mapping holds % saved mapping(s). Nothing was changed.', v_mappings;
  end if;
  execute 'select count(*) from mfin.import_preset where source_system <> ''GENERIC_CSV''' into v_presets;
  if v_presets > 0 then
    raise exception 'C14b-1 rollback refused: % preset(s) other than GENERIC_CSV exist; roll C14b-1s back first. Nothing was changed.', v_presets;
  end if;
end $$;

drop function if exists mfin.fn_mfin_import_template(jsonb);
drop function if exists mfin.fn_mfin_import_presets(jsonb);
drop function if exists mfin.fn_mfin_import_mappings(jsonb);
drop function if exists mfin.fn_mfin_import_mapping_save(jsonb);
drop function if exists mfin.fn_mfin_import_mapping_delete(jsonb);
drop function if exists mfin.fn_mfin_import_mapping_json(uuid);

-- Dropping a table does not fire its no-delete trigger.
drop table mfin.import_mapping;
drop table mfin.import_preset;
drop function if exists mfin.fn_mfin_guard_import_mapping_shape();
drop function if exists mfin.fn_mfin_guard_import_mapping_no_delete();
drop function if exists mfin.fn_mfin_import_mapping_problems(text, jsonb, jsonb);

do $$
begin
  if to_regclass('mfin.import_mapping') is not null or to_regclass('mfin.import_preset') is not null then
    raise exception 'Rollback incomplete: a C14b-1 table still exists.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin'
             and p.proname in ('fn_mfin_import_template', 'fn_mfin_import_presets', 'fn_mfin_import_mappings', 'fn_mfin_import_mapping_save',
                               'fn_mfin_import_mapping_delete', 'fn_mfin_import_mapping_problems', 'fn_mfin_import_mapping_json',
                               'fn_mfin_guard_import_mapping_shape', 'fn_mfin_guard_import_mapping_no_delete')) then
    raise exception 'Rollback incomplete: a C14b-1 function remains.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

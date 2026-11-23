-- Rollback for mfin_c14b1s_01_source_presets_PROPOSED.sql
-- Deletes the 34 source-system presets (everything not GENERIC_CSV). Presets are never deleted by clients; the no-delete
-- trigger is disabled for this one statement and re-enabled in the same transaction.
-- ⚠️ REFUSES if any saved mapping (deleted or not) was based on one of them: the mapping would lose its origin.
begin;

do $$
begin
  if not exists (select 1 from mfin.import_preset where source_system <> 'GENERIC_CSV') then
    raise exception 'C14b-1s rollback refused: no source-system presets found (not applied?). Nothing was changed.';
  end if;
  if exists (select 1 from mfin.import_mapping m join mfin.import_preset p on p.id = m.based_on_preset_id where p.source_system <> 'GENERIC_CSV') then
    raise exception 'C14b-1s rollback refused: % saved mapping(s) are based on a source-system preset. Nothing was changed.',
      (select count(*) from mfin.import_mapping m join mfin.import_preset p on p.id = m.based_on_preset_id where p.source_system <> 'GENERIC_CSV');
  end if;
end $$;

alter table mfin.import_preset disable trigger trg_mfin_import_preset_no_delete;
delete from mfin.import_preset where source_system <> 'GENERIC_CSV';
alter table mfin.import_preset enable trigger trg_mfin_import_preset_no_delete;

do $$
begin
  if exists (select 1 from mfin.import_preset where source_system <> 'GENERIC_CSV')
     or (select count(*) from mfin.import_preset where source_system = 'GENERIC_CSV') <> 6
     or (select tgenabled from pg_trigger where tgname = 'trg_mfin_import_preset_no_delete' and tgrelid = 'mfin.import_preset'::regclass) <> 'O' then
    raise exception 'Rollback incomplete.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

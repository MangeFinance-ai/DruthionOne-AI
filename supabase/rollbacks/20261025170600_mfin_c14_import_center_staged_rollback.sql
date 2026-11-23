-- Rollback for mfin_c14_01_import_center_staged_PROPOSED.sql
--
-- ⚠️ REFUSES WHILE ANY STAGED IMPORT EXISTS. Dropping mfin.import_stage_job / import_stage_row would erase
-- the only record of which file content was committed through the Import Center (and so the re-run
-- guard), while the records those imports created stay. What happens to that history is not this
-- file's decision; nothing is changed. (The IMPORT_* rows in mfin.audit_event are kept either way.)
--
-- Removes exactly what C14 added:
--   - the role_interface_privilege rows recorded in mfin.migration_grant_ledger under 'C14' (IMPORT grants
--     that existed before C14, e.g. P2_05's on MFIN_ADM_IMPORT, are untouched), then those ledger rows;
--   - the five RPCs, fn_mfin_import_stage_core, the helpers, the no-delete trigger function;
--   - the two tables.
-- fn_mfin_import_run and fn_mfin_import_run_core are not touched (C14 never changed them).
--
-- Run this BEFORE C10b's and C10's rollbacks (theirs refuse while the ledger holds C14 rows).
begin;

do $$
declare v_jobs bigint;
begin
  if to_regclass('mfin.import_stage_job') is null then
    raise exception 'C14 rollback refused: mfin.import_stage_job not found; C14 does not look applied. Nothing was changed.';
  end if;
  execute 'select count(*) from mfin.import_stage_job' into v_jobs;
  if v_jobs > 0 then
    raise exception 'C14 rollback refused: mfin.import_stage_job holds % staged import(s). Nothing was changed.', v_jobs;
  end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code not in ('C10', 'C10b', 'C14')) then
    raise exception 'C14 rollback refused: mfin.migration_grant_ledger has rows from later files. Roll those back first. Nothing was changed.';
  end if;
end $$;

-- Grants C14 added, and only those.
delete from admin.role_interface_privilege rip
using mfin.migration_grant_ledger g
where g.migration_code = 'C14'
  and rip.role_id = g.role_id and rip.interface_id = g.interface_id and rip.privilege_id = g.privilege_id;
delete from mfin.migration_grant_ledger where migration_code = 'C14';

drop function if exists mfin.fn_mfin_import_stage(jsonb);
drop function if exists mfin.fn_mfin_import_preview(jsonb);
drop function if exists mfin.fn_mfin_import_jobs(jsonb);
drop function if exists mfin.fn_mfin_import_commit(jsonb);
drop function if exists mfin.fn_mfin_import_discard(jsonb);
drop function if exists mfin.fn_mfin_import_stage_core(text, text, jsonb, boolean);
drop function if exists mfin.fn_mfin_import_center_refuse(uuid, text, text, text, jsonb);
drop function if exists mfin.fn_mfin_import_center_job_json(uuid);
drop function if exists mfin.fn_mfin_import_center_content_hash(jsonb);
drop function if exists mfin.fn_mfin_import_center_normalise(jsonb);
drop function if exists mfin.fn_mfin_import_center_gate(text);
drop function if exists mfin.fn_mfin_import_center_screen(text);
drop function if exists mfin.fn_mfin_import_center_core_patch();

-- Dropping a table does not fire its no-delete trigger; both are empty (checked above).
drop table mfin.import_stage_row;
drop table mfin.import_stage_job;
drop function if exists mfin.fn_mfin_guard_import_stage_no_delete();

do $$
begin
  if to_regclass('mfin.import_stage_job') is not null or to_regclass('mfin.import_stage_row') is not null then
    raise exception 'Rollback incomplete: a C14 table still exists.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'mfin'
               and (p.proname like 'fn_mfin_import_center_%' or p.proname in ('fn_mfin_import_stage', 'fn_mfin_import_preview', 'fn_mfin_import_jobs',
                    'fn_mfin_import_commit', 'fn_mfin_import_discard', 'fn_mfin_import_stage_core', 'fn_mfin_guard_import_stage_no_delete'))) then
    raise exception 'Rollback incomplete: a C14 function remains.';
  end if;
  if exists (select 1 from mfin.migration_grant_ledger where migration_code = 'C14') then
    raise exception 'Rollback incomplete: C14 ledger rows remain.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_run(text,text,jsonb,boolean)') is null
     or to_regprocedure('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)') is null then
    raise exception 'Rollback broke the live import: fn_mfin_import_run or its core is missing.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

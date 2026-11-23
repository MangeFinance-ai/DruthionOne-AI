-- ############################################################################################################
-- ##  APPLY ONLY AFTER THIS FRONTEND IS DEPLOYED — the build that registers 'mfin.administration.import_center' ##
-- ##  (src/features/mfin/mfin-component-registry.ts, ImportCenterScreen). Applied before it, the Import page   ##
-- ##  resolves to no component and disappears (it fails closed — nothing worse — but nobody can import).      ##
-- ############################################################################################################
--
-- Druthion One / MFin C14b-6f — the frontend flag: MFIN_ADM_IMPORT now opens the staged Import Center.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b6f_01_import_center_flag_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b6f_01_import_center_flag_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b6f_01_import_center_flag_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It changes one column of one row.
--
-- WHAT
--   admin.application_interface MFIN_ADM_IMPORT: component_key 'mfin.administration.import' → 'mfin.administration.import_center'.
--   Same interface, same route (/mfin/administration/import), same grants: only the screen it opens changes, from the
--   old screen (fn_mfin_import_run) to the staged Import Center (stage → preview → commit / discard, the migration run,
--   opening balances as the opening-tb type).
--   This is the flag C14b-6's preflight requires; apply C14b-6 only after this, and only once the new screen works.
--
-- DECISIONS (flagged)
--   D1  The flag is data the platform already reads (CLAUDE.md rule 5): the registry resolves the key through a frozen
--       allowlist, so the row can only point at a screen the deployed build contains.
--   D2  Nothing else on the row changes (route, name, display order, navigability), and no grant changes.
--
-- Schema: admin. Transactional.

begin;

do $$
declare v_n int; v_key text;
begin
  select count(*), min(component_key) into v_n, v_key from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status;
  if v_n <> 1 then raise exception 'C14b-6f preflight: expected exactly one active MFIN_ADM_IMPORT row, found %. Nothing was changed.', v_n; end if;
  if v_key = 'mfin.administration.import_center' then raise exception 'C14b-6f preflight: already applied. Nothing was changed.'; end if;
  if v_key is distinct from 'mfin.administration.import' then
    raise exception 'C14b-6f preflight (drift): MFIN_ADM_IMPORT''s component_key is %, expected ''mfin.administration.import''. Nothing was changed.', coalesce(quote_literal(v_key), 'null');
  end if;
  if to_regprocedure('mfin.fn_mfin_import_stage(jsonb)') is null or to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)') is null
     or to_regprocedure('mfin.fn_mfin_import_tb_check(bigint,uuid,date,jsonb)') is null or to_regclass('mfin.import_preset') is null then
    raise exception 'C14b-6f preflight: the screen needs C14, C14b-1, C14b-3, C14b-4 and C14b-5 applied. Nothing was changed.';
  end if;
end $$;

update admin.application_interface set component_key = 'mfin.administration.import_center'
where interface_code = 'MFIN_ADM_IMPORT' and status and component_key = 'mfin.administration.import';

do $$
begin
  if (select component_key from admin.application_interface where interface_code = 'MFIN_ADM_IMPORT' and status) <> 'mfin.administration.import_center' then
    raise exception 'C14b-6f: the flag was not set. Rolled back.';
  end if;
  raise notice 'C14b-6f applied: MFIN_ADM_IMPORT opens the staged Import Center. C14b-6 may now be applied.';
end $$;

notify pgrst, 'reload schema';

commit;

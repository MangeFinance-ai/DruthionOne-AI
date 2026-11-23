-- Druthion One / MFin Build Playbook C14c — the old import path refuses open-ar duplicates the way C14 does.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14c_01_old_import_open_ar_duplicates_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14c_01_old_import_open_ar_duplicates_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14c_01_old_import_open_ar_duplicates_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It writes no data and no journal.
-- ⚠️ Applies AFTER C14 (mfin_c14_01_import_center_staged, live). Roll it back BEFORE rolling C14 back.
--    C14's own preflight looks for the unfixed line, so re-applying C14 needs C14c rolled back first.
--
-- ============================================================================
-- THE DEFECT (C14 D13)
-- ============================================================================
-- mfin.fn_mfin_import_run_core (the old import's body, 20260930236000) refuses an open-ar row whose reference
-- already exists for that customer by comparing the invoice line text exactly:
--     and l.description = 'Opening balance — ' || v_key))
-- It therefore misses a reference in another letter case, and every opening invoice dated before the book's
-- first period, whose line reads 'Opening balance — <reference> (dated <date>)'. C14 closed the gap only in
-- the staged path's copy (substitution 4). This file closes it in the old path, so both paths agree.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
-- The live core is rewritten with exactly one text substitution: that line becomes C14's substitution 4,
-- read from C14's own live mfin.fn_mfin_import_center_core_patch() (row 4). Nothing is retyped, so the two
-- paths compare the same way character for character. Nothing else changes.
--   Pinned (PART 1 / PART 3): body md5 before f61d6b75ba004274262b1d598fc033b8, after d22a3751951f783f201861ba5da83e3f.
--   ⚠️ "Before" is PRODUCTION's body, captured 2026-10-24 (live-snapshots/fn_mfin_import_run_core_2026-10-24.sql).
--   It is the 20260930236000 body character for character but with CRLF line endings (409 of them), so its
--   md5 is not the repo text's (9dc351ff…, LF). The migration was evidently applied from a Windows working copy
--   (core.autocrlf; see the repo's .gitattributes); no repo change made it. Whitespace only: no behaviour differs.
--   C14's substitutions are single-line, so they apply to the CRLF body exactly once each; the rewrite below
--   keeps every CRLF, so "after" is the live body with substitution 4 and nothing else.
--
-- C14's drift check needs no change. C14 derives its copy as "live core + substitutions 1-4". On the fixed
-- core substitution 4 finds nothing to replace (its old text is gone) and 1-3 still apply, so the patched
-- live core equals C14's copy exactly. PART 3 asserts this. C14's VERIFY section 0 (readiness) counts the
-- open-ar line in either form.
--
-- The old wrapper mfin.fn_mfin_import_run, its privilege checks and everything else in the core are unchanged.
-- Existing duplicates are not touched: the VERIFY lists any the gap has already caused.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_md5 text; v_old text; v_new text; v_n int;
begin
  if to_regprocedure('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)') is null then
    raise exception 'C14c preflight: mfin.fn_mfin_import_run_core not found. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_import_center_core_patch()') is null or to_regprocedure('mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)') is null then
    raise exception 'C14c preflight: C14 is not applied (fn_mfin_import_center_core_patch / fn_mfin_import_stage_core missing). Nothing was changed.';
  end if;
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure;
  if v_md5 = 'd22a3751951f783f201861ba5da83e3f' then raise exception 'C14c preflight: already applied. Nothing was changed.'; end if;
  if v_md5 <> 'f61d6b75ba004274262b1d598fc033b8' then
    raise exception 'C14c preflight (drift): fn_mfin_import_run_core body md5 is %, expected f61d6b75ba004274262b1d598fc033b8. Nothing was changed.', v_md5;
  end if;
  select old_text, new_text into v_old, v_new from mfin.fn_mfin_import_center_core_patch() where ord = 4;
  if v_old is distinct from 'and l.description = ''Opening balance — '' || v_key))' then
    raise exception 'C14c preflight (drift): C14''s substitution 4 is not the open-ar duplicate line. Nothing was changed.';
  end if;
  select (length(p.prosrc) - length(replace(p.prosrc, v_old, ''))) / length(v_old) into v_n
  from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure;
  if v_n <> 1 then raise exception 'C14c preflight: the open-ar line occurs % time(s) in the core, expected once. Nothing was changed.', v_n; end if;
  perform set_config('c14c.journal_baseline', (select count(*) from mfin.journal_entry)::text, true);
end $$;

-- ============================================================================
-- PART 2 — Rewrite the core with C14's substitution 4.
-- ============================================================================
do $$
declare v_def text; v_old text; v_new text; v_n int;
begin
  select old_text, new_text into v_old, v_new from mfin.fn_mfin_import_center_core_patch() where ord = 4;
  v_def := pg_get_functiondef('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old);
  if v_n <> 1 then raise exception 'C14c: the open-ar line occurs % time(s) in the definition, expected once.', v_n; end if;
  execute replace(v_def, v_old, v_new);   -- create or replace: same signature, owner, SECURITY DEFINER, search_path, grants
end $$;
-- As before (20260930239000): internal, called only through the fn_mfin_import_run wrapper.
revoke all on function mfin.fn_mfin_import_run_core(text, text, jsonb, boolean) from public, anon, authenticated;

-- ============================================================================
-- PART 3 — Closing assertions.
-- ============================================================================
do $$
declare v_src text; v_patched text; v_stage text; k record;
begin
  select p.prosrc into v_src from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure;
  if md5(v_src) <> 'd22a3751951f783f201861ba5da83e3f' then
    raise exception 'fn_mfin_import_run_core is not the expected fixed body (md5 %).', md5(v_src);
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)'::regprocedure
                 and p.prosecdef and exists (select 1 from unnest(p.proconfig) c where c like 'search_path=%')
                 and not has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) then
    raise exception 'fn_mfin_import_run_core lost SECURITY DEFINER / search_path, or became client-executable.';
  end if;
  -- Both paths agree: C14's copy is still exactly the (fixed) live core with C14's substitutions.
  v_patched := v_src;
  for k in select * from mfin.fn_mfin_import_center_core_patch() order by ord loop v_patched := replace(v_patched, k.old_text, k.new_text); end loop;
  select p.prosrc into v_stage from pg_proc p where p.oid = 'mfin.fn_mfin_import_stage_core(text,text,jsonb,boolean)'::regprocedure;
  if v_stage is distinct from v_patched then raise exception 'C14''s fn_mfin_import_stage_core no longer matches the patched live core.'; end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'fn_mfin_import_run is no longer executable by authenticated.';
  end if;
  if (select count(*) from mfin.journal_entry)::text <> current_setting('c14c.journal_baseline') then raise exception 'Journal tables changed during C14c.'; end if;
  raise notice 'C14c applied: fn_mfin_import_run_core now refuses open-ar duplicates case-insensitively and in the "(dated …)" form, exactly as C14''s staged path; C14 copy still in sync.';
end $$;

notify pgrst, 'reload schema';

commit;

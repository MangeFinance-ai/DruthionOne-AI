-- ############################################################################################################
-- ##  DO NOT APPLY until the frontend uses the staged path.                                                  ##
-- ##  The preflight refuses unless MFIN_ADM_IMPORT's component_key is 'mfin.administration.import_center'    ##
-- ##  (the flag the switched Import screen sets — see FLAG below).                                           ##
-- ############################################################################################################
--
-- Druthion One / MFin C14b-6 — retire the old import path: clients may no longer call mfin.fn_mfin_import_run.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b6_01_retire_old_import_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b6_01_retire_old_import_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b6_01_retire_old_import_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It changes grants only.
--
-- ============================================================================
-- WHAT (owner decision 10: revoke, don't drop)
-- ============================================================================
--   REVOKE EXECUTE on mfin.fn_mfin_import_run(text, text, jsonb, boolean) from public, anon and authenticated.
--   fn_mfin_post_opening_balances(jsonb) must already be revoked (C14b-0); this file asserts it and does not repeat it.
--   Nothing is dropped: the bodies stay (the staged path's own internal copies are separate functions), service_role
--   keeps whatever it has, and the old import_job history rows stay readable.
--
-- ============================================================================
-- FLAG (proposed; set by the frontend switch, not by this file)
-- ============================================================================
--   The Import screen today is registered as component_key 'mfin.administration.import' and calls fn_mfin_import_run.
--   When the staged Import Center ships, its frontend registers a NEW allowlisted key 'mfin.administration.import_center'
--   (src/features/mfin/mfin-component-registry.ts) and its own proposed SQL file switches the interface row:
--       update admin.application_interface set component_key = 'mfin.administration.import_center'
--        where interface_code = 'MFIN_ADM_IMPORT' and component_key = 'mfin.administration.import';
--   Because an unknown key fails closed in the registry, that row can only be switched once a frontend that renders the
--   staged screen is deployed — which is what makes it a safe flag for this file. Until then this preflight refuses.
--   That file is supabase/ats-adoption/mfin_c14b6f_01_import_center_flag_PROPOSED.sql (C14b-6f). Its rollback refuses
--   while this file is applied.
--
-- DECISIONS (flagged)
--   D1  The flag is the interface row's component_key, not a new table or setting: it is already data the platform reads,
--       and it cannot be "on" while the old screen is the one mounted.
--   D2  Requires C14b-0 (opening balances revoked) and C14b-3 (the staged opening-tb path, which replaces both functions'
--       use from the screen and Getting Started).
--
-- Schema: mfin. Transactional.

begin;

do $$
declare v_key text;
begin
  if to_regprocedure('mfin.fn_mfin_import_run(text,text,jsonb,boolean)') is null then
    raise exception 'C14b-6 preflight: mfin.fn_mfin_import_run(text,text,jsonb,boolean) not found. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_opening_balances(jsonb)') is not null
     and (has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute')
          or has_function_privilege('anon', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute')) then
    raise exception 'C14b-6 preflight: C14b-0 is not applied (clients can still execute fn_mfin_post_opening_balances). Apply C14b-0 first. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_opening_balances_staged(jsonb)') is null then
    raise exception 'C14b-6 preflight: C14b-3 (the staged opening-balance path) is not applied. Nothing was changed.';
  end if;
  select ai.component_key into v_key from admin.application_interface ai where ai.interface_code = 'MFIN_ADM_IMPORT' and ai.status;
  if v_key is distinct from 'mfin.administration.import_center' then
    raise exception 'C14b-6 preflight: DO NOT APPLY until the frontend uses the staged path. MFIN_ADM_IMPORT''s component_key is %, not ''mfin.administration.import_center''. Nothing was changed.', coalesce(quote_literal(v_key), 'missing');
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'C14b-6 preflight: authenticated already cannot execute fn_mfin_import_run (already applied?). Nothing was changed.';
  end if;
end $$;

revoke execute on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) from public, anon, authenticated;

do $$
begin
  if has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'C14b-6: a client can still execute fn_mfin_import_run (a role-level grant?). Rolled back.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_import_stage(jsonb)', 'execute')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_import_commit(jsonb)', 'execute') then
    raise exception 'C14b-6: the staged path is not executable by authenticated. Rolled back.';
  end if;
  raise notice 'C14b-6 applied: fn_mfin_import_run and fn_mfin_post_opening_balances are server-only; imports go through the staged path.';
end $$;

notify pgrst, 'reload schema';

commit;

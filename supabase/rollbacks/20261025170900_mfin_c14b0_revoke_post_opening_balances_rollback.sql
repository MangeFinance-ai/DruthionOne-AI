-- Rollback for mfin_c14b0_01_revoke_post_opening_balances_PROPOSED.sql
--
-- ⚠️ Re-opens the hole C14b-0 closed (see its header): authenticated may again call fn_mfin_post_opening_balances,
-- which posts unvalidated journal lines. Roll back only to restore the exact pre-C14b-0 state.
-- Refuses while C14b-6 (which requires C14b-0) is applied, i.e. while fn_mfin_import_run is not client-executable.
begin;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_post_opening_balances(jsonb)') is null then
    raise exception 'C14b-0 rollback refused: fn_mfin_post_opening_balances not found. Nothing was changed.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then
    raise exception 'C14b-0 rollback refused: authenticated can already execute it; C14b-0 does not look applied. Nothing was changed.';
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'C14b-0 rollback refused: C14b-6 is applied (fn_mfin_import_run is revoked); roll C14b-6 back first. Nothing was changed.';
  end if;
end $$;

grant execute on function mfin.fn_mfin_post_opening_balances(jsonb) to authenticated;

do $$
begin
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then
    raise exception 'Rollback incomplete: authenticated still cannot execute fn_mfin_post_opening_balances.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

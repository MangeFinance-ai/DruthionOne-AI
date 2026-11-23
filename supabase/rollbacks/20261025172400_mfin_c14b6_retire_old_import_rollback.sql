-- Rollback for mfin_c14b6_01_retire_old_import_PROPOSED.sql
-- Re-grants EXECUTE on mfin.fn_mfin_import_run to authenticated (as 20260930234000 granted it). It does NOT re-grant
-- fn_mfin_post_opening_balances: that revoke is C14b-0's, and C14b-0's own rollback refuses while this file is applied.
-- The component_key flag is not touched (it belongs to the frontend switch).
begin;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_import_run(text,text,jsonb,boolean)') is null then raise exception 'C14b-6 rollback refused: fn_mfin_import_run not found. Nothing was changed.'; end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'C14b-6 rollback refused: authenticated can already execute fn_mfin_import_run (C14b-6 not applied?). Nothing was changed.';
  end if;
end $$;

grant execute on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) to authenticated;

do $$
begin
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'execute') then
    raise exception 'Rollback incomplete.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

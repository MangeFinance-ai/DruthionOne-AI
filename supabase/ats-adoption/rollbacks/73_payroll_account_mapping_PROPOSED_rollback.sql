-- ROLLBACK for file 73 (ledger 20261119073000). PROPOSED, NOT APPLIED.
-- Drops the objects file 73 created, in reverse order. REFUSES while any mapping row exists: those rows are the owner's account choices (and history) and are never destroyed silently.
-- It replaces no function, so there is nothing to restore. If the owner wants the mappings discarded, the owner does that deliberately first (the guard trigger blocks DELETE, so: alter table mfin.payroll_account_map disable trigger trg_mfin_payroll_account_map_guard; delete from mfin.payroll_account_map;) and then runs this file.
begin;
do $preflight$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119073000') then
    raise exception 'PAY73_ROLLBACK_DRIFT: ledger row 20261119073000 is not there; file 73 is not applied. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.payroll_account_map) then
    raise exception 'PAY73_ROLLBACK_REFUSED: mfin.payroll_account_map holds % row(s). Rolling back would destroy them. Nothing was changed.', (select count(*) from mfin.payroll_account_map);
  end if;
  -- Later files depend on these objects.
  if exists (select 1 from pg_constraint k where k.contype = 'f' and k.confrelid in ('mfin.payroll_account_map'::regclass, 'mfin.payroll_account_role'::regclass)
               and k.conrelid not in ('mfin.payroll_account_map'::regclass, 'mfin.payroll_account_role'::regclass)) then
    raise exception 'PAY73_ROLLBACK_REFUSED: another table references the payroll account tables (a later file is applied). Roll that back first. Nothing was changed.';
  end if;
end $preflight$;
drop function mfin.fn_mfin_payroll_account_map_readiness(uuid);
drop function mfin.fn_mfin_payroll_account_map_save(uuid, jsonb);
drop function mfin.fn_mfin_payroll_account_map_list(uuid);
drop table mfin.payroll_account_map;      -- drops its trigger and policies
drop function mfin.fn_mfin_payroll_account_map_guard();
drop function mfin.fn_mfin_payroll_account_refusal(uuid, uuid, text);
drop table mfin.payroll_account_role;
notify pgrst, 'reload schema';
delete from supabase_migrations.schema_migrations where version = '20261119073000';
commit;

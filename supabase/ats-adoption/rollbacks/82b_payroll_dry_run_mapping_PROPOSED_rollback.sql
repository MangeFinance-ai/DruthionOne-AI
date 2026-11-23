-- ROLLBACK for file 82b. Mapping rows are never deleted (the guard forbids it): they are set INACTIVE so the history stays. Then the ledger row is removed.
-- Refuses if a later file is applied or any run of this entity has been posted (the postings reference the accounts this seed chose).
begin;
do $$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076700') then raise exception 'PAY82B_ROLLBACK_DRIFT: file 82b is not applied. Nothing was changed.'; end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076700') then raise exception 'PAY82B_ROLLBACK_DRIFT: a later migration is applied. Nothing was changed.'; end if;
  if exists (select 1 from mfin.payroll_run_posting p join wfo.wfo_payroll_run r on r.run_id = p.run_id where r.legal_entity_uuid = '637b7c29-c58e-4e46-b433-46f1be77ba14') then
    raise exception 'PAY82B_ROLLBACK_DRIFT: a run of this entity has been posted. Reverse the postings first. Nothing was changed.'; end if;
end $$;
update mfin.payroll_account_map set status = 'INACTIVE', updated_at = now() where legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14' and status = 'ACTIVE' and note = 'file 82b seed: DTSPVTLTD dry run';
delete from supabase_migrations.schema_migrations where version = '20261119076700';
notify pgrst, 'reload schema';
commit;

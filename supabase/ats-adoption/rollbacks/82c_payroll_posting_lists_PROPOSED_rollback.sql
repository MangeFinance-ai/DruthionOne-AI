-- ROLLBACK for file 82c: drops the two read functions and the ledger row. They hold no data, so nothing is lost. Refuses if a later file is applied.
begin;
do $$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119076800') then raise exception 'PAY82C_ROLLBACK_DRIFT: file 82c is not applied. Nothing was changed.'; end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076800') then raise exception 'PAY82C_ROLLBACK_DRIFT: a later migration is applied. Nothing was changed.'; end if;
end $$;
drop function mfin.fn_mfin_payroll_legal_entities();
drop function mfin.fn_mfin_payroll_runs(date);
delete from supabase_migrations.schema_migrations where version = '20261119076800';
notify pgrst, 'reload schema';
commit;

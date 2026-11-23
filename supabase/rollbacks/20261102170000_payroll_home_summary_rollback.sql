-- Rollback for file 35: drops wfo.fn_payroll_home_summary and its ledger row.
begin;
drop function if exists wfo.fn_payroll_home_summary(bigint);
delete from supabase_migrations.schema_migrations where version = '20261102170000';
notify pgrst, 'reload schema';
commit;

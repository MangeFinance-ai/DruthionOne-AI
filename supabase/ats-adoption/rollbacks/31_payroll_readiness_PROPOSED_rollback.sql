-- Rollback for file 31: drops wfo.fn_payroll_readiness and its ledger row.
begin;
drop function if exists wfo.fn_payroll_readiness(bigint, date);
delete from supabase_migrations.schema_migrations where version = '20261102130000';
notify pgrst, 'reload schema';
commit;

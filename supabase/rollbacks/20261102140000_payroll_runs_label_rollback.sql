-- Rollback for file 32: the label goes back to "Monthly Payroll".
begin;
update admin.application_interface set interface_name = 'Monthly Payroll' where interface_code = 'MFIN_MONTHLY_PAYROLL' and interface_name = 'Pay runs';
delete from supabase_migrations.schema_migrations where version = '20261102140000';
notify pgrst, 'reload schema';
commit;

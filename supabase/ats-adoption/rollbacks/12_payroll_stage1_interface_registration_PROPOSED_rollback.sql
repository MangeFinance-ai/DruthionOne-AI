-- Rollback for 12_payroll_stage1_interface_registration_PROPOSED.sql
-- Removes MFIN_MONTHLY_PAYROLL and puts the Payroll module back at display_order 99.
-- Grants on the interface (file 17) must be rolled back first, or the delete is refused by the FK.
begin;

delete from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL';
update admin.application_module set display_order = 99 where module_id = 26 and application_id = 4;
delete from supabase_migrations.schema_migrations where version = '20261020110000';

notify pgrst, 'reload schema';

commit;

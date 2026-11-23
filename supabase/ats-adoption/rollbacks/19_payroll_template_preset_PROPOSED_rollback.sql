-- Rollback for 19: removes only the PAYSLIP_IN preset.
begin;
delete from mfin.invoice_template where legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14'::uuid and template_code = 'PAYSLIP_IN' and template_type = 'PAYROLL';
delete from supabase_migrations.schema_migrations where version = '20261030190000';
notify pgrst, 'reload schema';
commit;

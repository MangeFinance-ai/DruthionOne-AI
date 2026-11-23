-- ROLLBACK of file 23: removes only the PAYSLIP_US template of DTS LLC (legal entity 2070b9fc-bb45-4ba1-b99a-0ed15795d788) and its ledger row. Invoice templates are untouched.
begin;
delete from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_code = 'PAYSLIP_US' and template_type = 'PAYROLL';
delete from supabase_migrations.schema_migrations where version = '20261031130000';
notify pgrst, 'reload schema';
commit;

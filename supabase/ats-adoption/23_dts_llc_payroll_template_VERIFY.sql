-- READ-ONLY. Verify file 23. Nothing here writes.
select version, name from supabase_migrations.schema_migrations where version = '20261031130000';
select template_code, template_type, layout_code, issuer_display_name, issuer_address_lines, logo_path, field_options, is_default, status
from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid order by template_type, template_code;
-- must be one row: exactly one default active PAYROLL template for DTS LLC
select count(*) as default_payroll_templates from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_type = 'PAYROLL' and is_default and status = 'ACTIVE';
-- must be empty: DTS LLC's invoice templates still have their own default and none is PAYROLL
select id from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_type <> 'PAYROLL' and template_code = 'PAYSLIP_US';

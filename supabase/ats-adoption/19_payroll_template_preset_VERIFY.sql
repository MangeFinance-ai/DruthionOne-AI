-- Read-only.
select id, organization_id, legal_entity_id, template_code, template_name, template_type, layout_code, issuer_display_name,
       issuer_address_lines, footer_text, field_options, is_default, status
from mfin.invoice_template where organization_id = 181 order by template_type, template_code;
-- Expect the existing CLASSIC invoice row (INVOICE) untouched, plus PAYSLIP_IN (PAYROLL, PAYSLIP, default, ACTIVE).

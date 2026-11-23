-- PROPOSED -- NOT APPLIED. Payroll build, file 19: the preset PAYROLL template for organization 181.
-- Copied from the owner's sample payslip (brief section 8). THE OWNER MUST CONFIRM the company name, address and CIN
-- before relying on it; a correction is a new file, never an edit of an applied one.
-- ⚠️ MUST NOT RUN BEFORE FILE 18 is applied (it needs the template_type column, and file 18 patches the invoice readers so
-- an invoice never picks this PAYROLL default). The preflight below refuses if 18 has not run. Idempotent: does nothing if PAYSLIP_IN already exists for that legal entity.
-- LOGO: logo_path stays NULL on purpose. The payslip logo comes from the ORGANIZATION (the one uploaded on Administration > Organizations > edit > Organization Logo,
-- bucket organization-logos); the app uses it whenever a template has no logo_path of its own. Set logo_path here only to give this template a different logo.
-- NO TEMPLATE = BASIC PAYSLIP: an organization with no PAYROLL template prints the basic payslip (name, logo, currency, earnings, deductions, net pay). This file is
-- what gives org 181 the India layout (days rows, CIN, amount in words); without it org 181 prints the basic one.
-- Records itself in supabase_migrations.schema_migrations as 20261030190000.

begin;

do $preflight$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'invoice_template' and column_name = 'template_type') then
    raise exception 'PAYROLL_PRESET_DRIFT: mfin.invoice_template.template_type is missing (apply file 18 first).';
  end if;
  if not exists (select 1 from mfin.legal_entity where id = '637b7c29-c58e-4e46-b433-46f1be77ba14'::uuid and organization_id = 181) then
    raise exception 'PAYROLL_PRESET_DRIFT: legal entity 637b7c29-c58e-4e46-b433-46f1be77ba14 is not organization 181''s.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261030190000') then
    raise exception 'PAYROLL_PRESET_DRIFT: ledger row 20261030190000 already exists.';
  end if;
end $preflight$;

insert into mfin.invoice_template
  (organization_id, legal_entity_id, template_code, template_name, template_type, layout_code,
   issuer_display_name, issuer_address_lines, logo_path, footer_text, field_options, is_default, status)
select 181, '637b7c29-c58e-4e46-b433-46f1be77ba14'::uuid, 'PAYSLIP_IN', 'DTS Payslip (India)', 'PAYROLL', 'PAYSLIP',
       'DRUTHION TECHNOLOGY SERVICES PRIVATE LIMITED',
       array['6-5-125 Type2 - 40, Road, SF colony, Vanastalipuram, Hayathnagar,', 'Hyderabad- 500070, Telangana'],
       null, 'This is a computer-generated pay slip. Signature is not required.',
       '{"variant":"IN","registrationLabel":"CIN","registrationValue":"U62020TS2026PTC212337"}'::jsonb, true, 'ACTIVE'
where not exists (select 1 from mfin.invoice_template
                  where legal_entity_id = '637b7c29-c58e-4e46-b433-46f1be77ba14'::uuid and template_code = 'PAYSLIP_IN');

do $postcheck$
begin
  if (select count(*) from mfin.invoice_template where organization_id = 181 and template_type = 'PAYROLL' and is_default and status = 'ACTIVE') <> 1 then
    raise exception 'PAYROLL_PRESET_DRIFT: postcheck failed, expected exactly one default active PAYROLL template for organization 181.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261030190000', 'payroll_template_preset');

commit;

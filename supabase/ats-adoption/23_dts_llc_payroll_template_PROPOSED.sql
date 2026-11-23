-- PROPOSED -- NOT APPLIED. Payroll build, file 23: the PAYROLL template for DTS LLC (organization 178, USD).
-- ADDRESS AND EIN ARE BLANK ON PURPOSE BECAUSE THEY HAVE NOT BEEN SUPPLIED. NOTHING IN THIS FILE IS INVENTED. DO NOT TYPE A GUESS INTO THEM.
-- Legal entity 2070b9fc-bb45-4ba1-b99a-0ed15795d788 "DTS LLC" only. The other entity of org 178 ("DTS PVT LTD", 8530cf95-a6a7-4230-8812-2e458a1fe2b7) is left alone.
-- Same basic PAYSLIP layout, US variant: title "Earnings Statement, pay period MM/DD/YYYY to MM/DD/YYYY", dollars, no days rows, no amount in words, no CIN, no PT, no PF.
-- code PAYSLIP_US, issuer_display_name 'DTS LLC', logo_path NULL (the logo comes from the organization), address lines empty, no registration number, is_default, ACTIVE.
-- ORDER: after file 18 (template_type column) AND after the app version that filters invoice templates by type is deployed (file 19 has the same rule).
-- Records itself in supabase_migrations.schema_migrations as 20261031130000 (name dts_llc_payroll_template). Idempotent: does nothing if PAYSLIP_US already exists for that entity.
--
-- WHEN THE ADDRESS AND EIN ARE SUPPLIED, run this one UPDATE (a new reviewed step, never an edit of this file once applied):
--   update mfin.invoice_template
--      set issuer_address_lines = array['<address line 1>', '<address line 2>'],   -- at most 6 lines
--          field_options = jsonb_build_object('variant', 'US', 'registrationLabel', 'EIN', 'registrationValue', '<the EIN exactly as issued>'),
--          updated_at = now()
--    where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_code = 'PAYSLIP_US';

begin;

do $preflight$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'invoice_template' and column_name = 'template_type') then
    raise exception 'PAYROLL_US_TEMPLATE_DRIFT: mfin.invoice_template.template_type is missing (apply file 18 first). Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.legal_entity where id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and organization_id = 178) then
    raise exception 'PAYROLL_US_TEMPLATE_DRIFT: legal entity 2070b9fc-bb45-4ba1-b99a-0ed15795d788 is not organization 178''s. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261031130000') then
    raise exception 'PAYROLL_US_TEMPLATE_DRIFT: ledger row 20261031130000 already exists. Nothing was changed.';
  end if;
end $preflight$;

insert into mfin.invoice_template
  (organization_id, legal_entity_id, template_code, template_name, template_type, layout_code,
   issuer_display_name, issuer_address_lines, logo_path, footer_text, field_options, is_default, status)
select 178, '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid, 'PAYSLIP_US', 'DTS Payslip (US)', 'PAYROLL', 'PAYSLIP',
       'DTS LLC', '{}'::text[], null, null, '{"variant":"US"}'::jsonb, true, 'ACTIVE'
where not exists (select 1 from mfin.invoice_template
                  where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_code = 'PAYSLIP_US');

do $postcheck$
begin
  if (select count(*) from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_type = 'PAYROLL' and is_default and status = 'ACTIVE') <> 1 then
    raise exception 'PAYROLL_US_TEMPLATE_DRIFT: postcheck failed, expected exactly one default active PAYROLL template for DTS LLC.';
  end if;
  if exists (select 1 from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788'::uuid and template_code = 'PAYSLIP_US'
             and (field_options ? 'registrationValue' or cardinality(issuer_address_lines) > 0 or logo_path is not null)) then
    raise exception 'PAYROLL_US_TEMPLATE_DRIFT: postcheck failed, the template carries an address, a registration number or a logo it should not.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261031130000', 'dts_llc_payroll_template');

commit;

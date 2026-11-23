-- PROPOSED. APPLY ONLY AFTER THE APP CODE IS DEPLOYED, otherwise the menu shows entries the app cannot render.
-- Tax forms, file 2 of 3: the two menu rows. Records itself in supabase_migrations.schema_migrations as 20261111094000 (name tax_forms_navigation).
-- Needs 20261111093000_tax_forms_store applied first: the two screens call its functions, so a menu row with no function behind it would show a page that cannot load.
--
--   MFIN_TAX_FORMS     "Tax forms"     PAGE  application 4 (MFIN), module MFIN_DOCUMENTS (looked up by code), parent none, route /mfin/documents/tax-forms,
--                                      component_key mfin.documents.tax_forms, navigable, display_order 20 (Document Vault is 10).
--   WFO_MY_TAX_FORMS   "My tax forms"  PAGE  application 5 (WFO), the module that holds WFO_MY_PAYSLIPS (looked up, not assumed), parent none, route /wfo/tax-forms,
--                                      component_key wfo.me.tax-forms, navigable, display_order 15 (My Payslips is 10, My Leave 40).
-- With a second page, the MFIN sidebar draws the Documents module under its own DOCUMENTS heading, so Document Vault no longer reads as the last Reporting entry.
-- The INSERT shape is file 40's (status true; interface_id from its sequence).
--
-- GRANTS: this file writes none. The insert trigger of files 24 and 26 is expected to give MFIN_ADMIN (MFIN_TAX_FORMS) and WFO_ADMIN (WFO_MY_TAX_FORMS) their
-- admin privileges. Run 20261111094000_tax_forms_navigation_VERIFY.sql straight after and read what it lists. Everyone else (PAYROLL_ADMIN, EMPLOYEE) is in the
-- separate review file 20261111094000_tax_forms_grants_REVIEW.sql, which the owner decides on.
-- Uniqueness: no unique constraint on interface_code, route or component_key is known, so the preflight checks all three, and that the display orders are free.

begin;

do $preflight$
declare
  v_docs bigint;
  v_my bigint;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261111094000') then
    raise exception 'TAX_FORMS_NAV_DRIFT: ledger row 20261111094000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111093000') then
    raise exception 'TAX_FORMS_NAV_DRIFT: apply 20261111093000_tax_forms_store first (the screens call its functions). Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 4 and application_code = 'MFIN' and status = true)
     or not exists (select 1 from admin.application where application_id = 5 and application_code = 'WFO' and status = true) then
    raise exception 'TAX_FORMS_NAV_DRIFT: application 4 (MFIN) or 5 (WFO) is missing or inactive. Nothing was changed.';
  end if;
  if (select count(*) from admin.application_module where application_id = 4 and module_code = 'MFIN_DOCUMENTS' and status = true) <> 1 then
    raise exception 'TAX_FORMS_NAV_DRIFT: module MFIN_DOCUMENTS (application 4) is missing, inactive or ambiguous. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_DOC_VAULT' and status = true) then
    raise exception 'TAX_FORMS_NAV_DRIFT: MFIN_DOC_VAULT is missing. Nothing was changed.';
  end if;
  select module_id into v_docs from admin.application_module where application_id = 4 and module_code = 'MFIN_DOCUMENTS' and status = true;
  select module_id into v_my from admin.application_interface where interface_code = 'WFO_MY_PAYSLIPS' and application_id = 5 and status = true;
  if v_my is null then
    raise exception 'TAX_FORMS_NAV_DRIFT: WFO_MY_PAYSLIPS (application 5) is missing, so its module cannot be found. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS')) then
    raise exception 'TAX_FORMS_NAV_DRIFT: MFIN_TAX_FORMS or WFO_MY_TAX_FORMS already exists. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where route in ('/mfin/documents/tax-forms', '/wfo/tax-forms')) then
    raise exception 'TAX_FORMS_NAV_DRIFT: route /mfin/documents/tax-forms or /wfo/tax-forms is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where component_key in ('mfin.documents.tax_forms', 'wfo.me.tax-forms')) then
    raise exception 'TAX_FORMS_NAV_DRIFT: component_key mfin.documents.tax_forms or wfo.me.tax-forms is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where module_id = v_docs and parent_interface_id is null and display_order = 20 and status = true) then
    raise exception 'TAX_FORMS_NAV_DRIFT: another Documents page already has display_order 20. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where module_id = v_my and parent_interface_id is null and display_order = 15 and status = true) then
    raise exception 'TAX_FORMS_NAV_DRIFT: another My Workspace page already has display_order 15. Nothing was changed.';
  end if;
end $preflight$;

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
values
  (4, (select module_id from admin.application_module where application_id = 4 and module_code = 'MFIN_DOCUMENTS' and status = true), null,
   'MFIN_TAX_FORMS', 'Tax forms',
   'Form 16, Form 12BB, W-2 and W-4 for each employee: upload and issue the employer forms, approve or return the employee declarations.',
   true, 'PAGE', '/mfin/documents/tax-forms', 'mfin.documents.tax_forms', true, 20),
  (5, (select module_id from admin.application_interface where interface_code = 'WFO_MY_PAYSLIPS' and application_id = 5 and status = true), null,
   'WFO_MY_TAX_FORMS', 'My tax forms',
   'The tax forms payroll has issued to you, and your own declarations (Form 12BB or W-4).',
   true, 'PAGE', '/wfo/tax-forms', 'wfo.me.tax-forms', true, 15);

do $postcheck$
begin
  if not exists (select 1 from admin.application_interface ai join admin.application_module m on m.module_id = ai.module_id and m.module_code = 'MFIN_DOCUMENTS'
                 where ai.interface_code = 'MFIN_TAX_FORMS' and ai.status and ai.application_id = 4 and ai.interface_type = 'PAGE' and ai.route = '/mfin/documents/tax-forms'
                   and ai.component_key = 'mfin.documents.tax_forms' and ai.is_navigable and ai.parent_interface_id is null and ai.display_order = 20) then
    raise exception 'TAX_FORMS_NAV_DRIFT: postcheck failed, MFIN_TAX_FORMS is not as specified. Rolling back.';
  end if;
  if not exists (select 1 from admin.application_interface ai
                 where ai.interface_code = 'WFO_MY_TAX_FORMS' and ai.status and ai.application_id = 5 and ai.interface_type = 'PAGE' and ai.route = '/wfo/tax-forms'
                   and ai.component_key = 'wfo.me.tax-forms' and ai.is_navigable and ai.parent_interface_id is null and ai.display_order = 15
                   and ai.module_id = (select module_id from admin.application_interface where interface_code = 'WFO_MY_PAYSLIPS')) then
    raise exception 'TAX_FORMS_NAV_DRIFT: postcheck failed, WFO_MY_TAX_FORMS is not as specified. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261111094000', 'tax_forms_navigation');

commit;

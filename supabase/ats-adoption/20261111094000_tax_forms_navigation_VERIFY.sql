-- supabase/ats-adoption/20261111094000_tax_forms_navigation_VERIFY.sql
-- READ ONLY. Expected after the PROPOSED file: two rows, one per menu row.
--   MFIN_TAX_FORMS   module MFIN_DOCUMENTS, route /mfin/documents/tax-forms, key mfin.documents.tax_forms, order 20; documents_pages 2;
--                    roles lists MFIN_ADMIN (from the insert trigger) and nothing else until the REVIEW file runs.
--   WFO_MY_TAX_FORMS same module as My Payslips, route /wfo/tax-forms, key wfo.me.tax-forms, order 15;
--                    roles lists WFO_ADMIN (from the insert trigger) and nothing else until the REVIEW file runs.
-- If MFIN_ADMIN or WFO_ADMIN is missing, STOP and report. Do not grant by hand.

select
  ai.interface_code, ai.interface_name, m.module_code, ai.route, ai.component_key, ai.display_order, ai.is_navigable, ai.status,
  (select count(*) from admin.application_interface x where x.module_id = ai.module_id and x.status and x.parent_interface_id is null) as pages_in_module,
  (select string_agg(r.role_code || ':' || p.privilege_code, ', ' order by r.role_code, p.privilege_code)
     from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id join admin.privilege p on p.privilege_id = rip.privilege_id
     where rip.interface_id = ai.interface_id and rip.status and rip.effect = 'ALLOW') as roles,
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261111094000') as ledger_row
from admin.application_interface ai
join admin.application_module m on m.module_id = ai.module_id
where ai.interface_code in ('MFIN_TAX_FORMS', 'WFO_MY_TAX_FORMS')
order by 1;

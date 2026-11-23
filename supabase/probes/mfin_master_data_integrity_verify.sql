-- ═══════════════════════════════════════════════════════════════════════════════
-- VERIFY 20260930239000 — MFIN master-data and document integrity. Read-only.
-- One row per check: check | PASS/FAIL | detail
-- ═══════════════════════════════════════════════════════════════════════════════
with chk as (
  select 'M01 twelve unique indexes' c,
         (select count(*) from pg_indexes where schemaname = 'mfin' and indexname in (
           'account_chart_code_norm_uq','customer_org_code_norm_uq','vendor_org_code_norm_uq','project_org_code_norm_uq',
           'payment_term_org_code_norm_uq','service_item_chart_code_norm_uq','legal_entity_currency_pair_uq',
           'legal_entity_currency_one_functional_uq','receipt_entity_number_norm_uq','payment_entity_number_norm_uq',
           'journal_entry_book_number_uq','ap_invoice_vendor_ref_norm_uq')) = 12 ok, '' d
  union all
  select 'M02 fourteen guard triggers enabled',
         (select count(*) from pg_trigger where not tgisinternal and tgenabled = 'O' and tgname in (
           'trg_mfin_normalize_customer','trg_mfin_normalize_vendor','trg_mfin_normalize_project','trg_mfin_normalize_payment_term',
           'trg_mfin_normalize_service_item','trg_mfin_account_hierarchy','trg_mfin_service_item_guard',
           'trg_mfin_legal_entity_currency_guard','trg_mfin_ar_invoice_header_guard','trg_mfin_ap_invoice_header_guard',
           'trg_mfin_ar_invoice_line_guard','trg_mfin_ap_invoice_line_guard','trg_mfin_receipt_guard','trg_mfin_payment_guard')) = 14, ''
  union all
  select 'M03 CHECKs validated',
         (select count(*) from pg_constraint where connamespace = 'mfin'::regnamespace and convalidated and conname in (
           'project_dates_chk','project_money_chk','payment_term_days_chk','journal_entry_line_amounts_chk')) = 4, ''
  union all
  select 'M04 service items and legal-entity currencies: 3 permissive policies each, none for anon',
         (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'service_item' and permissive = 'PERMISSIVE') = 3
         and (select count(*) from pg_policies where schemaname = 'mfin' and tablename = 'legal_entity_currency' and permissive = 'PERMISSIVE') = 3
         and not exists (select 1 from pg_policies where schemaname = 'mfin' and tablename in ('service_item','legal_entity_currency') and 'anon' = any (roles)), ''
  union all
  select 'M05 create RPCs: public name callable, *_core internal',
         (select bool_and(has_function_privilege('authenticated', w, 'EXECUTE') and not has_function_privilege('anon', w, 'EXECUTE'))
          from unnest(array['mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)','mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)',
                            'mfin.fn_mfin_create_receipt(jsonb)','mfin.fn_mfin_create_payment(jsonb)','mfin.fn_mfin_create_manual_journal(jsonb,jsonb)']) w)
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)', 'EXECUTE')
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_create_ap_invoice_core(jsonb,jsonb)', 'EXECUTE')
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_create_receipt_core(jsonb)', 'EXECUTE')
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_create_payment_core(jsonb)', 'EXECUTE')
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_create_manual_journal_core(jsonb,jsonb)', 'EXECUTE'), ''
  union all
  select 'M06 idempotency claims are internal',
         not has_table_privilege('authenticated', 'mfin.document_request', 'SELECT')
         and (select relrowsecurity from pg_class where oid = 'mfin.document_request'::regclass),
         (select count(*) from mfin.document_request)::text || ' claim(s)'
  union all
  select 'M07 Import runs in import context',
         to_regprocedure('mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)') is not null
         and position('mfin.import_context' in (select prosrc from pg_proc where oid = 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)'::regprocedure)) > 0
         and has_function_privilege('authenticated', 'mfin.fn_mfin_import_run(text,text,jsonb,boolean)', 'EXECUTE')
         and not has_function_privilege('authenticated', 'mfin.fn_mfin_import_run_core(text,text,jsonb,boolean)', 'EXECUTE'), ''
  union all
  select 'M08 Products & Services registered, grants mirrored from Chart of Accounts',
         (select count(*) from admin.application_interface where interface_code = 'MFIN_ADM_SERVICE_ITEM' and status and is_navigable) = 1
         and not exists (select rip.role_id, rip.privilege_id from admin.role_interface_privilege rip
                         join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_COA' where rip.status
                         except select rip.role_id, rip.privilege_id from admin.role_interface_privilege rip
                         join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ADM_SERVICE_ITEM' where rip.status),
         (select count(*) from admin.user_role ur join admin.application_interface ai on ai.interface_id = ur.interface_id
          where ai.interface_code = 'MFIN_ADM_SERVICE_ITEM' and ur.status)::text || ' assignment(s)'
  union all
  select 'M09 every MFIN organization has the W-9 list',
         not exists (select 1 from (select distinct organization_id from mfin.legal_entity) o
                     where (select count(*) from admin.code_value v join admin.code_list l on l.id = v.code_list_id
                            where l.list_code = 'W9_STATUS' and v.organization_id = o.organization_id) < 4), ''
  union all
  select 'M10 anon holds nothing in mfin',
         not exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace and has_function_privilege('anon', p.oid, 'EXECUTE'))
         and not exists (select 1 from information_schema.role_table_grants where table_schema = 'mfin' and grantee = 'anon'), ''
  union all
  select 'M11 every functional currency row agrees with its legal entity',
         not exists (select 1 from mfin.legal_entity_currency x join mfin.legal_entity le on le.id = x.legal_entity_id
                     where x.is_functional <> (x.currency_code = le.functional_currency_code)), ''
)
select c, case when ok then 'PASS' else 'FAIL' end, d from chk order by c;

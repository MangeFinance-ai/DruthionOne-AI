-- SNAPSHOT for file 73. READ-ONLY. Run BEFORE applying and paste the output.
-- 1. nothing from this file exists yet (expected: 0, 0, 0)
select (select count(*) from pg_class where relnamespace = 'mfin'::regnamespace and relname in ('payroll_account_role', 'payroll_account_map')) as tables,
       (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname like 'fn\_mfin\_payroll\_account%' escape '\') as functions,
       (select count(*) from supabase_migrations.schema_migrations where version = '20261119073000') as ledger_row;
-- 2. the ledger latest is OLDER than this file's version (expected: latest < 20261119073000; on 18 Nov 2026 it was 20261118022744)
select max(version) as ledger_latest, max(version) < '20261119073000' as file_is_newer from supabase_migrations.schema_migrations;
-- 3. the interface the functions check exists (expected: 1 row)
select interface_id, interface_code, route from admin.application_interface where interface_code = 'MFIN_PAYROLL_SETUP';
-- 4. the columns the file relies on (expected: every row present = true; any false means stop and tell Claude)
select x.t, x.c, exists (select 1 from information_schema.columns k where k.table_schema = split_part(x.t, '.', 1) and k.table_name = split_part(x.t, '.', 2) and k.column_name = x.c) as present
from (values
  ('mfin.legal_entity','organization_id'), ('mfin.chart_of_accounts','legal_entity_id'), ('mfin.account','chart_of_accounts_id'), ('mfin.account','account_type_code'),
  ('mfin.account','allow_posting'), ('mfin.account','control_account'), ('mfin.account','customer_required'), ('mfin.account','vendor_required'),
  ('mfin.account','project_required'), ('mfin.account','resource_required'), ('mfin.account','tax_code_required'), ('mfin.account','department_required'),
  ('mfin.accounting_book','book_type'), ('mfin.bank_account','gl_account_id'),
  ('wfo.wfo_payroll_authority','legal_entity_uuid'), ('wfo.wfo_payroll_authority','statutory_codes'),
  ('wfo.wfo_payroll_component_config','statutory_code'), ('wfo.wfo_payroll_component_config','is_active'), ('wfo.wfo_payroll_component_config','organization_id')
) as x(t, c) order by 1, 2;
-- 5. what the readiness will need to find: the statutory codes in use and the entities (informational)
select 'config' as src, organization_id, statutory_code from wfo.wfo_payroll_component_config where is_active is true and nullif(btrim(statutory_code), '') is not null group by 1, 2, 3 order by 2, 3;
select organization_id, legal_entity_code, functional_currency_code, status from mfin.legal_entity order by 1, 2;

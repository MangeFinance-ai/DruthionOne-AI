-- Read-only. Run after file 38.
select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name, p.prosecdef as security_definer, p.proconfig as fixed_search_path,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       (p.prosecdef and p.proconfig is not null and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) as ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname in ('fn_payroll_statutory_obligations', 'fn_payroll_statutory_save_authority', 'fn_payroll_statutory_record_payment', 'fn_payroll_statutory_record_filing', 'fn_payroll_statutory_void', 'fn_payroll_statutory_payment_sheet') order by 1;
select c.relname as table_name, c.relrowsecurity as rls_on, (select count(*) from pg_policies where schemaname = 'wfo' and tablename = c.relname) as policies,
       has_table_privilege('authenticated', c.oid, 'select') as authenticated_select, (has_table_privilege('authenticated', c.oid, 'insert') or has_table_privilege('authenticated', c.oid, 'update') or has_table_privilege('authenticated', c.oid, 'delete')) as authenticated_can_write,
       (select count(*) from pg_policies where schemaname = 'wfo' and tablename = c.relname and cmd = 'DELETE') as delete_policies
from pg_class c where c.relnamespace = 'wfo'::regnamespace and c.relname in ('wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing') order by 1;
select 'all three tables are empty (nothing is typed into this file)' as check_name,
       (select count(*) from wfo.wfo_payroll_authority) + (select count(*) from wfo.wfo_payroll_statutory_payment) + (select count(*) from wfo.wfo_payroll_statutory_filing) = 0 as ok;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102200000' and name = 'payroll_statutory') as present;

-- Read-only. Run after file 36.
select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name, p.prosecdef as security_definer, p.proconfig as fixed_search_path,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       (p.prosecdef and p.proconfig is not null and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) as ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname in ('fn_wfo_save_payroll_calendar', 'fn_wfo_payroll_calendar_periods', 'fn_payroll_setup_summary') order by 1;
select 'rls on, 5 policies, no delete policy' as check_name,
       (select relrowsecurity from pg_class where oid = 'wfo.wfo_payroll_calendar'::regclass) and (select count(*) from pg_policies where schemaname = 'wfo' and tablename = 'wfo_payroll_calendar') = 5
       and not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_payroll_calendar' and cmd = 'DELETE') as ok;
select 'no direct write for authenticated' as check_name,
       not has_table_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'insert') and not has_table_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'update')
       and not has_table_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'delete') and not has_any_column_privilege('authenticated', 'wfo.wfo_payroll_calendar', 'insert,update') as ok;
select 'table is empty until someone saves a calendar' as check_name, (select count(*) from wfo.wfo_payroll_calendar) as rows_now;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102180000' and name = 'payroll_calendar') as present;

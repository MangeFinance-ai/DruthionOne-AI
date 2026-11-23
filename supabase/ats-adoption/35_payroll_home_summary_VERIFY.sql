-- Read-only. Run after file 35.
select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name, p.prosecdef as security_definer, p.proconfig as fixed_search_path,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       (p.prosecdef and p.proconfig is not null and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) as ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname = 'fn_payroll_home_summary';
select 'function touches no employee or secret column' as check_name,
       position('wfo_employee' in d) = 0 and position('first_name' in d) = 0 and position('_enc' in d) = 0 as ok
from (select pg_get_functiondef('wfo.fn_payroll_home_summary(bigint)'::regprocedure) as d) s;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102170000' and name = 'payroll_home_summary') as present;

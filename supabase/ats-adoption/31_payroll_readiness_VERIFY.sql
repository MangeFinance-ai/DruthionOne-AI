-- Read-only. Run after file 31.
select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name, p.prosecdef as security_definer, p.proconfig as fixed_search_path,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       (p.prosecdef and p.proconfig is not null and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) as ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname = 'fn_payroll_readiness';
select 'function names no secret column' as check_name,
       position('account_last4' in d) = 0 and position('_enc' in d) = 0 and position('pan_last4' in d) = 0 as ok
from (select pg_get_functiondef('wfo.fn_payroll_readiness(bigint,date)'::regprocedure) as d) s;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102130000' and name = 'payroll_readiness') as present;

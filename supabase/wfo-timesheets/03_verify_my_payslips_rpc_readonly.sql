-- Read-only verification for proposed 20261022100000 WFO My Payslips RPCs.
select n.nspname as schema_name, p.proname, pg_get_function_identity_arguments(p.oid) as arguments,
       p.prosecdef as security_definer, p.proconfig as settings,
       md5(pg_get_functiondef(p.oid)) as live_md5, pg_get_functiondef(p.oid) as live_definition
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'wfo' and p.proname in ('fn_my_payslips','fn_my_payslip_detail')
order by p.proname;

select routine_schema, routine_name, grantee, privilege_type
from information_schema.routine_privileges
where routine_schema = 'wfo' and routine_name in ('fn_my_payslips','fn_my_payslip_detail')
order by routine_name, grantee;

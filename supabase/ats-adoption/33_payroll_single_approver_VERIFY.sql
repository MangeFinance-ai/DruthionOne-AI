-- Read-only. Run after file 33 (the same checks apply after its rollback with the opposite expectation for the first column).
select md5(pg_get_functiondef('wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure)) as approve_md5_now,
       '78b7136de226f8faf54605974eef1971' as md5_before_file_33,
       position('ORG_ADMIN' in pg_get_functiondef('wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure)) > 0 as org_admin_exception_present;
select p.prosecdef as security_definer, p.proconfig as fixed_search_path, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute,
       has_function_privilege('anon', p.oid, 'execute') as anon_can_execute
from pg_proc p where p.oid = 'wfo.fn_wfo_approve_payroll_run(uuid)'::regprocedure;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102150000' and name = 'payroll_single_approver') as present;
-- Who would be affected: people holding ORG_ADMIN per organization (they may approve their own runs after this file).
select ur.organization_id, count(distinct ur.auth_user_id) as org_admins
from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' where ur.status group by 1 order by 1;

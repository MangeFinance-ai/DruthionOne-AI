-- Read-only.
select p.proname, pg_get_function_identity_arguments(p.oid) args,
       has_function_privilege('anon', p.oid, 'execute') anon_exec, has_function_privilege('public', p.oid, 'execute') public_exec,
       has_function_privilege('authenticated', p.oid, 'execute') authenticated_exec
from pg_proc p where p.pronamespace = 'wfo'::regnamespace
  and p.proname in ('fn_payslip_access','fn_payslip_templates','fn_payslip_document','fn_payroll_register') order by 1;
-- Expect 4 rows; anon/public false; authenticated true for templates, document, register only.
select c.relrowsecurity as rls_on, has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'select') as authenticated_can_read
from pg_class c where c.oid = 'wfo.wfo_payroll_download_log'::regclass;

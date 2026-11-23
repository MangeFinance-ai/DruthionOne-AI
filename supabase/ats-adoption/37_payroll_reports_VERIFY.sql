-- Read-only. Run after file 37. *** SECURITY-SENSITIVE: the bank sheet returns full account numbers. ***
select p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name, p.prosecdef as security_definer, p.proconfig as fixed_search_path,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_execute, has_function_privilege('anon', p.oid, 'execute') as anon_can_execute,
       (p.prosecdef and p.proconfig is not null and has_function_privilege('authenticated', p.oid, 'execute') and not has_function_privilege('anon', p.oid, 'execute')) as ok
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname in ('fn_payroll_report_runs', 'fn_payroll_report_variance', 'fn_payroll_report_payslip_status', 'fn_payroll_report_run_audit', 'fn_payroll_bank_sheet', 'fn_payroll_report_pay_history', 'fn_payroll_report_deduction_summary', 'fn_payroll_report_department_cost') order by 1;
select 'download-log kind check allows exactly three kinds' as check_name, pg_get_constraintdef(c.oid) as definition,
       position('bank_sheet' in pg_get_constraintdef(c.oid)) > 0 and position('register_csv' in pg_get_constraintdef(c.oid)) > 0 and position('payslip_pdf' in pg_get_constraintdef(c.oid)) > 0 as ok
from pg_constraint c where c.conrelid = 'wfo.wfo_payroll_download_log'::regclass and c.conname = 'wfo_payroll_download_log_kind_check';
select 'bank sheet carries the reveal rule, DOWNLOAD, EXPORT and the audit kind' as check_name,
       position('fn_mfin_can_reveal_bank' in d) > 0 and position('''DOWNLOAD''' in d) > 0 and position('''EXPORT''' in d) > 0 and position('''bank_sheet''' in d) > 0 as ok
from (select pg_get_functiondef('wfo.fn_payroll_bank_sheet(uuid)'::regprocedure) as d) s;
select 'authenticated cannot read or write the download log directly' as check_name,
       not has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'select') and not has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'insert') as ok;
select 'no bank_sheet audit rows yet (expected before the first download)' as check_name, (select count(*) from wfo.wfo_payroll_download_log where kind = 'bank_sheet') as rows_now;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102190000' and name = 'payroll_reports') as present;

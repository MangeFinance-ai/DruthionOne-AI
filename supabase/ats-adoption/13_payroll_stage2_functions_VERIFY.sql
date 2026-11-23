-- Read-only. The 12 granted functions and 3 helpers, with anon / PUBLIC / authenticated execute.
select p.proname, pg_get_function_identity_arguments(p.oid) as args, p.prosecdef as security_definer,
       p.proconfig as config,
       has_function_privilege('anon', p.oid, 'execute') as anon_exec,
       has_function_privilege('public', p.oid, 'execute') as public_exec,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_exec
from pg_proc p
where p.pronamespace = 'wfo'::regnamespace
  and p.proname in ('fn_wfo_generate_payroll_run','fn_wfo_cancel_payroll_run','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail',
                    'fn_wfo_payslip_detail','fn_wfo_set_payslip_line','fn_wfo_add_payslip_line','fn_wfo_remove_payslip_line',
                    'fn_wfo_approve_payslip','fn_wfo_publish_payslip','fn_wfo_approve_payroll_run','fn_wfo_publish_payroll_run',
                    'fn_payslip_recalc','fn_payslip_publish_core','fn_payroll_run_roll_status')
order by p.proname;
-- Expect 15 rows: anon_exec and public_exec false on all; authenticated_exec true on the 12 granted, false on the 3 helpers.

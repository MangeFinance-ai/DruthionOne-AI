-- READ-ONLY verification for file 54 (profile_functions, ledger 20261112230000). Run AFTER applying it. Run 54_..._SNAPSHOT.sql before and after.

-- 1. Grants: every function is SECURITY DEFINER, executable by authenticated, not by anon; the helper is executable by nobody (all expected values: true / true / false; helper false / false).
select p.oid::regprocedure as function, p.prosecdef as security_definer, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_exec, has_function_privilege('anon', p.oid, 'execute') as anon_exec
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname in ('fn_profile_completion', 'fn_employee_benefits_summary', 'fn_employee_compensation_get',
  'fn_employee_compensation_save', 'fn_employee_compensation_history', 'fn_compensation_dashboard', 'fn_wfo_set_employee_compensation', 'fn_wfo_employee_pay_status', 'fn_wfo_current_pay_lines') order by 1;

-- 2. ITEM 12, without needing a session: for every active employee, the gross the OLD function would have shown (sum of every open row) against the gross file 54 shows (latest row per type).
--    Rows where the two differ were being double counted before file 54.
select e.employee_number,
       (select coalesce(sum(c.amount), 0) from wfo.wfo_employee_compensation c where c.employee_id = e.employee_id and c.status and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date)) as old_gross,
       (select coalesce(sum(x.amount), 0) from (select distinct on (c.compensation_type) c.amount from wfo.wfo_employee_compensation c where c.employee_id = e.employee_id and c.status
          and c.effective_from <= current_date and (c.effective_to is null or c.effective_to >= current_date) order by c.compensation_type, c.effective_from desc) x) as new_gross
  from wfo.wfo_employee e where e.employment_status = 'active' order by 1;

-- 3. The cause: employees with more than one open compensation row for the same type: more than one open compensation row for the same person and type (the cause of item 12). Each row listed was double counted before file 54.
select employee_id, compensation_type, count(*) as open_rows from wfo.wfo_employee_compensation
 where status and effective_from <= current_date and (effective_to is null or effective_to >= current_date) group by 1, 2 having count(*) > 1 order by 1, 2;

-- 4. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112230000';

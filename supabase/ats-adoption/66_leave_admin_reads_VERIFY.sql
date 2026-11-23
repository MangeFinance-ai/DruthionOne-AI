-- READ-ONLY VERIFY for file 66. Run AFTER applying (as the SQL editor role these two return a "Not authorized" error, which is correct: they need an app session with READ on WFO_HR_LEAVE; test them from the app).
-- 1. Both exist, are SECURITY DEFINER, callable by authenticated and not anon.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_leave_admin_balances', 'fn_leave_admin_adjustments') order by 1;
-- 2. COMPARISON WITH THE LEAVE LIABILITY REPORT (it sums the ledger only, for the year; the balances function also counts a policy's entitlement until an ENTITLEMENT row exists).
--    These two numbers are the same whenever every person with a policy has an ENTITLEMENT row or a manual entry; "policy_only_days" is the difference.
select coalesce(sum(l.amount), 0) as ledger_days_owed_current_year, (select coalesce(sum(b.balance), 0) from wfo.wfo_employee e cross join lateral wfo.fn_leave_balance_rows(e.organization_id, extract(year from current_date)::integer, e.employee_id) b where e.employment_status in ('active', 'on_leave', 'on_notice')) as balance_function_days
  from wfo.wfo_leave_ledger l where l.leave_year = extract(year from current_date)::integer;
-- 3. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112278000';

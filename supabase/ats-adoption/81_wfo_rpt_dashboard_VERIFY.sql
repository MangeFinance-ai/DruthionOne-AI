-- VERIFY for file 81 (read-only; run in the SQL editor AFTER files 73 to 81 and the grants file 73g, as a signed-in organization admin via the app's RPC, or with `set local request.jwt.claims` for a test user).
-- 1. The function exists, is security definer, and is not callable by anon; the helper is not callable by authenticated.
select p.proname, p.prosecdef as security_definer, has_function_privilege('anon', p.oid, 'execute') as anon_can_run, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can_run
from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'wfo' and p.proname in ('fn_rpt_dashboard', 'fn_rpt_kpi_pick') order by 1;
-- expected: fn_rpt_dashboard true / false / true ; fn_rpt_kpi_pick true? (immutable sql, not security definer: false) / false / false.
-- 2. Ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112293000';
-- 3. In the app as an ORGANIZATION ADMIN: rpc fn_rpt_dashboard with {} returns scope ORG, a strip of up to 8 KPIs, and all seven sections. Check by hand:
--    a. strip total_employees equals sections.HEADCOUNT.kpis total_employees equals the row count of the Headcount report table (click-through reconciles).
--    b. sections.HEADCOUNT charts by_department, by_status and by_type each sum to total_employees (minus the people counted in 'missing').
--    c. a department id in p_filters changes every number and no other department's people appear.
-- 4. As HR MANAGER (after 73g and a Role Permissions Save): only HEADCOUNT and ATTENDANCE sections, scope TEAM, no COMPENSATION/DIVERSITY keys, payroll null, upcoming without birthdays unless WFO_HR_EMP_PERSONAL READ.
-- 5. As an EMPLOYEE with no report grant: fn_rpt_dashboard raises 42501 'Not authorized to view workforce reports.'
-- 6. Two organizations: a user of organization A never sees organization B's people, projects or payroll (repeat 3a with the other tenant's admin; the numbers must differ and must not mix).

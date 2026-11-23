-- READ-ONLY VERIFY for file 77. Run AFTER applying. The report functions need an app session with READ on WFO_RPT_COMPENSATION; as the SQL editor role the public one returns "No active session" (28000), which is correct.
-- 1. All five exist, the two report functions are SECURITY DEFINER, only the public one is callable by authenticated, none by anon.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility_must_be_s, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_rpt_compensation', 'fn_rpt_compensation_core', 'fn_rpt_comp_salary_rows', 'fn_rpt_comp_payslip_rows', 'fn_rpt_comp_group') order by 1;
-- 2. The search_path is pinned.
select p.proname, p.proconfig from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname like 'fn_rpt_comp%' order by 1;
-- 3. The suppression helper: 4 people in A and 3 in B merge into Other (7 >= 5, shown); C has 5 and stays. Expected suppressed = 7 and two points (C value 100 n 5, Other value 100 n 7).
select wfo.fn_rpt_comp_group('[{"label":"A","key":"a","n":4,"total":400},{"label":"B","key":"b","n":3,"total":300},{"label":"C","key":"c","n":5,"total":500}]'::jsonb, 'avg', 5) as grouped;
-- 4. Core as a postgres-role check against a real organization (replace 221 with an organization id): shape only, no pay printed except aggregates. Expect code COMPENSATION and no 'employee' key anywhere.
-- select jsonb_pretty(wfo.fn_rpt_compensation_core(221, 'ORG', null, '{}'::jsonb));
-- 5. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112289000';

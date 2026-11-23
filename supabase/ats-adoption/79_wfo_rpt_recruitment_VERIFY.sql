-- READ-ONLY VERIFY for file 79. Run AFTER applying. The report function needs an app session with READ on WFO_RPT_RECRUITMENT; as the SQL editor role it returns "No active session" (28000), which is correct.
-- 1. All four exist, the two report functions are SECURITY DEFINER, only the public one is callable by authenticated, none by anon.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility_must_be_s, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_rpt_recruitment', 'fn_rpt_recruitment_core', 'fn_rpt_rec_openings', 'fn_rpt_rec_apps') order by 1;
-- 2. The search_path is pinned.
select p.proname, p.proconfig from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname like 'fn_rpt_rec%' order by 1;
-- 3. Core against a real organization (replace 221): expect code RECRUITMENT, eight KPIs (cost_per_hire with `unavailable`), four charts (funnel, source_effectiveness, applicants_per_opening, skills_in_demand); zeros while the ATS tables are empty.
-- select jsonb_pretty(wfo.fn_rpt_recruitment_core(221, 'ORG', null, '{}'::jsonb));
-- 4. A malformed filter must raise 22023 (expected: error "A filter value is malformed.").
-- select wfo.fn_rpt_recruitment_core(221, 'ORG', null, '{"department_id":"not-a-uuid"}'::jsonb);
-- 5. Funnel must be non-increasing: each stage count <= the previous one (expected zero rows).
-- select f.label, f.value, lag(f.value) over (order by f.ord) as previous from (select p ->> 'label' as label, (p ->> 'value')::integer as value, ord from jsonb_array_elements(wfo.fn_rpt_recruitment_core(221, 'ORG', null, '{}'::jsonb) -> 'charts' -> 0 -> 'series' -> 0 -> 'points') with ordinality as t(p, ord)) f
--  where f.value > coalesce((select (p ->> 'value')::integer from jsonb_array_elements(wfo.fn_rpt_recruitment_core(221, 'ORG', null, '{}'::jsonb) -> 'charts' -> 0 -> 'series' -> 0 -> 'points') with ordinality as t(p, o2) where o2 = f.ord - 1), f.value);
-- 6. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112291000';

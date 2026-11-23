-- READ-ONLY VERIFY for file 78. Run AFTER applying. The report function needs an app session with READ on WFO_RPT_DIVERSITY; as the SQL editor role it returns "No active session" (28000), which is correct.
-- 1. All four exist, the two report functions are SECURITY DEFINER, only the public one is callable by authenticated, none by anon.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility_must_be_s, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_rpt_diversity', 'fn_rpt_diversity_core', 'fn_rpt_div_rows', 'fn_rpt_div_chart') order by 1;
-- 2. The search_path is pinned.
select p.proname, p.proconfig from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname like 'fn_rpt_div%' order by 1;
-- 3. Core against a real organization (replace 221): expect code DIVERSITY, four charts with a `missing` object each, and no per-person data.
-- select jsonb_pretty(wfo.fn_rpt_diversity_core(221, 'ORG', null, '{}'::jsonb));
-- 4. Suppression check: every point of every chart must be >= 5 (expected zero rows).
-- select c ->> 'id' as chart, pt ->> 'label' as grp, pt ->> 'value' as people
--   from jsonb_array_elements(wfo.fn_rpt_diversity_core(221, 'ORG', null, '{}'::jsonb) -> 'charts') c, jsonb_array_elements(c -> 'series' -> 0 -> 'points') pt where (pt ->> 'value')::integer < 5;
-- 5. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112290000';

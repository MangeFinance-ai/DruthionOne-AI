-- READ-ONLY VERIFY for file 75. Run AFTER applying. As the SQL editor role the function answers "No active session" (28000): correct. Test it as a real caller in ONE transaction that is rolled back (replace <AUTH-USER-UUID> with an organization admin's auth id, and set the organization the way the app does if your session needs it):
--   begin; select set_config('request.jwt.claims', json_build_object('sub', '<AUTH-USER-UUID>', 'role', 'authenticated')::text, true); set local role authenticated;
--   select jsonb_pretty(wfo.fn_rpt_attrition('{}'::jsonb));   -- then: filters, e.g. '{"department_id":"<uuid>"}'; a malformed one ('{"department_id":"x"}') must raise 22023; the same call as a user without READ on WFO_RPT_ATTRITION must raise 42501
--   rollback;
-- 1. ACL, volatility and definer flag. Public function: authenticated yes, anon no. Core: nobody but the owner and service_role.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, p.proconfig::text as config
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and (p.proname like 'fn\_rpt\_attrition%') order by 1;
-- 2. The exact ids the front end matches. Paste the jsonb returned by the call above in place of the literal to check them (must return no rows).
--   with r as (select '<paste the report json here>'::jsonb as j)
--   select 'missing kpi' as problem, k from unnest(array['exits','attrition_rate','retention_rate','turnover_rate','avg_tenure_leavers','regrettable']) k where not exists (select 1 from r, jsonb_array_elements(r.j -> 'kpis') x where x ->> 'key' = k)
--   union all select 'missing chart', c from unnest(array['attrition_trend','attrition_by_department','exits_by_month']) c where not exists (select 1 from r, jsonb_array_elements(r.j -> 'charts') x where x ->> 'id' = c);
-- 3. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112287000';

-- READ-ONLY VERIFY for file 74. Run AFTER applying. As the SQL editor role the function answers "No active session" (28000): correct. Test it as a real caller in ONE transaction that is rolled back (replace <AUTH-USER-UUID> with an organization admin's auth id, and set the organization the way the app does if your session needs it):
--   begin; select set_config('request.jwt.claims', json_build_object('sub', '<AUTH-USER-UUID>', 'role', 'authenticated')::text, true); set local role authenticated;
--   select jsonb_pretty(wfo.fn_rpt_headcount('{}'::jsonb));   -- then: filters, e.g. '{"department_id":"<uuid>"}'; a malformed one ('{"department_id":"x"}') must raise 22023; the same call as a user without READ on WFO_RPT_HEADCOUNT must raise 42501
--   rollback;
-- 1. ACL, volatility and definer flag. Public function: authenticated yes, anon no. Core, snapshot_ensure: nobody but the owner and service_role.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, p.proconfig::text as config
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and (p.proname like 'fn\_rpt\_headcount%') order by 1;
-- 2. The exact ids the front end matches. Paste the jsonb returned by the call above in place of the literal to check them (must return no rows).
--   with r as (select '<paste the report json here>'::jsonb as j)
--   select 'missing kpi' as problem, k from unnest(array['total_employees','active','on_leave_today','new_hires','exits','growth','manager_ratio','span_of_control','avg_tenure']) k where not exists (select 1 from r, jsonb_array_elements(r.j -> 'kpis') x where x ->> 'key' = k)
--   union all select 'missing chart', c from unnest(array['by_department','by_status','by_type','by_location','tenure_bands','headcount_trend','hires_exits']) c where not exists (select 1 from r, jsonb_array_elements(r.j -> 'charts') x where x ->> 'id' = c);
-- 3. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112286000';
-- 4. The snapshot (written by the first fn_rpt_headcount call of a month, for the month that just closed; frozen afterwards). After the first call by an authorized user this returns rows; calling again must not add rows.
select snapshot_month, count(*) as rows, sum(headcount) as headcount, sum(hires) as hires, sum(exits) as exits from wfo.wfo_headcount_snapshot group by 1 order by 1;
-- 5. Cross-check by hand (organization of your choice): head count at the close of the last day of the previous month, same definition as the report.
select e.organization_id, count(*) as headcount_at_last_month_end
  from wfo.wfo_employee e where wfo.fn_rpt_working_at(e.hire_date, e.last_working_date, e.employment_status, date_trunc('month', current_date)::date - 1) group by 1 order by 1;

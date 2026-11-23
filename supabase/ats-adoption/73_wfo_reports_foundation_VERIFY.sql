-- READ-ONLY VERIFY for file 73. Run AFTER applying. As the SQL editor role the report functions answer "No active session" (28000): that is correct; test them from the app.
-- 1. ACL: helpers callable by nobody but the owner and service_role; the two public functions by authenticated, not anon; all security definer with a pinned search_path.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false,
       has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, p.proconfig::text as config
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname like 'fn\_rpt\_%' order by 1;
-- 2. The six interface rows: active PAGE rows in the same module as WFO_RPT_HEADCOUNT.
select i.interface_id, i.interface_code, i.module_id = h.module_id as same_module_as_headcount, i.interface_type, i.route, i.component_key, i.display_order, i.status
  from admin.application_interface i join admin.application_interface h on h.interface_code = 'WFO_RPT_HEADCOUNT'
 where i.interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE') order by i.display_order;
-- 3. THE CASCADE (files 24 and 26 triggers). Each new interface must show ORG_ADMIN and WFO_ADMIN holding FULL_ACCESS plus EXPORT (and the other privileges). If a role or privilege is missing here the trigger failed soft: STOP and tell the owner.
select i.interface_code, r.role_code, string_agg(pr.privilege_code, ', ' order by pr.privilege_code) as privileges
  from admin.application_interface i
  join admin.role_interface_privilege rip on rip.interface_id = i.interface_id and rip.status and rip.effect = 'ALLOW'
  join admin.role r on r.role_id = rip.role_id and r.role_code in ('ORG_ADMIN', 'WFO_ADMIN')
  join admin.privilege pr on pr.privilege_id = rip.privilege_id
 where i.interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE')
 group by 1, 2 order by 1, 2;
-- 4. Tables: RLS on, no policy, no table privilege for the API roles (all three columns after the first must be false / 0).
select c.relname, c.relrowsecurity as rls_on_must_be_true, has_table_privilege('authenticated', c.oid, 'select') as authenticated_can_must_be_false, (select count(*) from pg_policies p where p.schemaname = 'wfo' and p.tablename = c.relname) as policies_must_be_0
  from pg_class c where c.oid in ('wfo.wfo_report_export_log'::regclass, 'wfo.wfo_headcount_snapshot'::regclass);
-- 5. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112285000';

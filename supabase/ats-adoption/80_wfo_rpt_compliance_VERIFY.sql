-- READ-ONLY VERIFY for file 80. Run AFTER applying. The report function needs an app session with READ on WFO_RPT_COMPLIANCE; as the SQL editor role it returns "No active session" (28000), which is correct.
-- 1. Both exist, are SECURITY DEFINER, only the public one is callable by authenticated, none by anon.
select p.oid::regprocedure::text as function, p.prosecdef as security_definer, p.provolatile as volatility_must_be_s, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_can, has_function_privilege('anon', p.oid, 'execute') as anon_can_must_be_false
  from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_rpt_compliance', 'fn_rpt_compliance_core') order by 1;
-- 2. The search_path is pinned.
select p.proname, p.proconfig from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname like 'fn_rpt_compliance%' order by 1;
-- 3. Agreement with the home card WFO_HR_DOC_COMPLIANCE: the three document counts below must equal the report's documents_awaiting_review, documents_rejected and documents_expiring_30d KPIs for an org-wide, unfiltered call (replace 221).
select count(*) filter (where review_status in ('SUBMITTED', 'UNDER_REVIEW')) as awaiting_review, count(*) filter (where review_status = 'REJECTED') as rejected,
       count(*) filter (where review_status = 'ACCEPTED' and expires_on between current_date and current_date + 30) as expiring_30d
  from wfo.wfo_employee_document where organization_id = 221 and status and review_status is not null and review_status <> 'SUPERSEDED';
-- 4. Core against a real organization (replace 221): expect code COMPLIANCE, seven KPIs, three charts (documents_by_status, certification_expiry, tasks_by_status), no document path or rejection reason anywhere.
-- select jsonb_pretty(wfo.fn_rpt_compliance_core(221, 'ORG', null, '{}'::jsonb));
-- 5. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112292000';

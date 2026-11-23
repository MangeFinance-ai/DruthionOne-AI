-- ================================================================================================================
-- Access-control watch — READ ONLY. Every statement is a SELECT. Nothing is created, changed or granted.
--
-- Purpose: the repeatable check behind docs/security-audit/14-ACCESS-CONTROL-WATCH-<date>.md and the role pack in
-- docs/security-audit/roles/. Run it against the DruthionOne project (ftvphmlllttgtpmmgzvp) with any role that can
-- read the catalogues (the SQL editor's default role is fine). First written 17 Nov 2026.
--
-- How to use it
--   Section A  -> save the three result sets as a new docs/security-audit/roles/role-access-snapshot-<date>.json
--                 (same shape as the 2026-11-17 file) and run scripts/security/build_role_access_pack.py on it.
--                 `git diff docs/security-audit/roles/role-access-matrix.csv` then shows every grant that changed.
--   Section B  -> each query is one watch item. A query that returns NO ROWS is clean, unless its header says
--                 it is a state report. Compare the rest with the previous watch report.
--
-- What it cannot see: deployed Edge Functions and their JWT setting (use `supabase functions list` or the
-- dashboard), Auth settings, and anything in a branch that has not been applied.
-- ================================================================================================================


-- ================================================================================================================
-- SECTION A — role snapshot (no personal data: counts only)
-- ================================================================================================================

-- A1. Roles with holder counts and where they are enabled.
select r.role_code as code, r.role_name as name, r.status as active, r.organization_id as org,
       a.application_code as app, r.org_assignable, r.is_platform_protected as protected,
       (select count(*) from admin.role_interface_privilege g where g.role_id = r.role_id and g.status) as grant_rows,
       (select count(distinct ur.auth_user_id) from admin.user_role ur where ur.role_id = r.role_id and ur.status) as holders,
       (select count(distinct ur.organization_id) from admin.user_role ur where ur.role_id = r.role_id and ur.status) as holder_orgs,
       (select count(*) from admin.organization_role o where o.role_id = r.role_id and o.status) as enabled_orgs,
       (select string_agg(a2.application_code, ',') from admin.role_application ra join admin.application a2 using (application_id)
         where ra.role_id = r.role_id and ra.status) as role_apps,
       r.role_description as description
from admin.role r
left join admin.application a on a.application_id = r.application_id
order by r.status desc, r.organization_id nulls first, r.role_code;

-- A2. Interface catalogue.
select a.application_code as app, ai.interface_code as code, ai.interface_name as name, p.interface_code as parent,
       ai.interface_type as typ, ai.status as active, ai.is_navigable as nav, ai.route
from admin.application_interface ai
join admin.application a using (application_id)
left join admin.application_interface p on p.interface_id = ai.parent_interface_id
order by a.application_code, ai.interface_code;

-- A3. Grants, one line per role. Letters: C R U D F(ull) A(pprove) P(ublish) W(download) I(mport) E(xport).
--     '!' after the letters = the interface is inactive.
with g as (
  select r.role_code, ai.interface_code, ai.status as ist,
         string_agg(case p.privilege_code when 'CREATE' then 'C' when 'READ' then 'R' when 'UPDATE' then 'U' when 'DELETE' then 'D'
                      when 'FULL_ACCESS' then 'F' when 'APPROVE' then 'A' when 'PUBLISH' then 'P' when 'DOWNLOAD' then 'W'
                      when 'IMPORT' then 'I' when 'EXPORT' then 'E' end, ''
           order by array_position(array['CREATE','READ','UPDATE','DELETE','FULL_ACCESS','APPROVE','PUBLISH','DOWNLOAD','IMPORT','EXPORT']::text[],
                                   p.privilege_code::text)) as letters
  from admin.role_interface_privilege rip
  join admin.role r using (role_id)
  join admin.application_interface ai using (interface_id)
  join admin.privilege p using (privilege_id)
  where rip.status and rip.effect = 'ALLOW'
  group by r.role_code, ai.interface_code, ai.status
)
select role_code, count(*) as n_ifaces,
       string_agg(interface_code || '=' || letters || case when ist then '' else '!' end, ' ' order by interface_code) as grants
from g group by role_code order by role_code;

-- A4. Totals (state report). Compare with the snapshot's meta.totals.
select (select count(*) from admin.role) as roles,
       (select count(*) from admin.application_interface) as interfaces,
       (select count(*) from admin.role_interface_privilege where status and effect = 'ALLOW') as active_allow_grants,
       (select count(*) from admin.role_interface_privilege where status and effect <> 'ALLOW') as non_allow_grants,
       (select count(*) from admin.user_role where status) as active_user_role_rows,
       (select count(*) from admin.user_role where status and interface_id is null) as user_role_rows_without_interface;


-- ================================================================================================================
-- SECTION B — watch items
-- ================================================================================================================

-- B1. [isolation] Tables in the product schemas with RLS OFF that a signed-in or signed-out caller can read.
select n.nspname || '.' || c.relname as table_name,
       has_table_privilege('anon', c.oid, 'SELECT') as anon_select,
       has_table_privilege('authenticated', c.oid, 'SELECT') as authenticated_select
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'ats') and c.relkind in ('r', 'p') and not c.relrowsecurity
  and (has_table_privilege('anon', c.oid, 'SELECT') or has_table_privilege('authenticated', c.oid, 'SELECT'));

-- B2. [active organization] wfo / mfin / ats tables with an organization_id, readable by authenticated, and NO
--     restrictive policy tied to admin.fn_caller_organization_id(). (admin is excluded on purpose: platform
--     administrators work across organizations there.)
--     Expected on 17 Nov: wfo.wfo_payroll_run, wfo.wfo_payslip (W-03); mfin.fx_rate (reads are still org-bound by its
--     permissive policy, which checks MFIN_ADM_SETUP READ in the row's organization -- known, low).
select n.nspname || '.' || c.relname as table_name
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname in ('wfo', 'mfin', 'ats') and c.relkind = 'r'
  and has_table_privilege('authenticated', c.oid, 'SELECT')
  and exists (select 1 from information_schema.columns col where col.table_schema = n.nspname and col.table_name = c.relname and col.column_name = 'organization_id')
  and not exists (select 1 from pg_policies p where p.schemaname = n.nspname and p.tablename = c.relname
                   and p.permissive = 'RESTRICTIVE' and coalesce(p.qual, '') ilike '%fn_caller_organization_id%')
order by 1;

-- B3. [authentication] Tables readable by authenticated with NO restrictive temporary-password guard.
--     (PostgREST's pre-request hook admin.fn_pre_request_guard is a second layer; this checks the table's own.)
--     Expected on 17 Nov: wfo.wfo_payroll_run, wfo.wfo_payslip (W-03); mfin.fx_rate; mfin.business_error (a global
--     error-message catalogue with no organization column -- known, harmless).
select n.nspname || '.' || c.relname as table_name
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'ats') and c.relkind = 'r' and c.relrowsecurity
  and has_table_privilege('authenticated', c.oid, 'SELECT')
  and not exists (select 1 from pg_policies p where p.schemaname = n.nspname and p.tablename = c.relname
                   and p.permissive = 'RESTRICTIVE' and coalesce(p.qual, '') ilike '%must_change_password%')
order by 1;

-- B4. [role -> interface] Policies that test a role CODE instead of an interface privilege. Each one grants access
--     outside the grant model.
--     Expected on 17 Nov: wfo hr_admin_payroll_run, hr_admin_payslip, hr_admin_payslip_earning (W-03);
--     wfo.wfo_quick_link admin_manage_links (not bound to the organization, but authenticated has no grant on the
--     table and it has no rows -- latent); admin.role role_select and admin.user_role insert/update/delete (these
--     name role_code only to keep the ADMIN role out of tenant reach -- correct, ignore).
select schemaname || '.' || tablename as table_name, policyname, cmd, roles::text as applies_to,
       (coalesce(qual, '') || coalesce(with_check, '')) ilike '%ur.organization_id%' as role_bound_to_org
from pg_policies
where (coalesce(qual, '') || coalesce(with_check, '')) ilike '%role_code%'
order by 1, 2;

-- B5. [role -> interface] SECURITY DEFINER functions that grant by a list of business role CODES without requiring
--     the role in the organization being read. Heuristic: a role_code IN (...) / = ANY(...) list naming an HR or
--     finance role, and no "ur.organization_id =" anywhere in the body.
--     Expected on 17 Nov: wfo.fn_pending_approvals, wfo.fn_apply_to_requirement (W-04);
--     admin.fn_is_platform_protected_role and wfo.fn_backfill_organization_administrators (hard-coded protected-role
--     list and an administrator-only backfill -- correct, ignore).
select n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'ats') and p.prosecdef and p.prokind = 'f'
  and pg_get_functiondef(p.oid) ~* 'role_code\)?(::text)?\s*(in\s*\(|=\s*any\s*\()[^)]*(HRMANAGER|WFO_ADMIN|HRADMIN|FINAD|AR_ADMIN|AP_ADMIN)'
  and pg_get_functiondef(p.oid) !~* 'ur\.organization_id\s*='
order by 1;

-- B6. [authentication] SECURITY DEFINER functions a signed-out caller can execute (SEC-013 / W-07).
--     Documented exceptions are excluded. Trigger and event-trigger functions are excluded: the API cannot call them.
--     Expected on 17 Nov: 20 rows, each verified to fail closed without a session. A NEW name here needs reading.
select n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')' as function_name,
       format_type(p.prorettype, null) as returns
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname in ('admin', 'wfo', 'mfin', 'ats', 'public') and p.prosecdef and p.prokind = 'f'
  and p.prorettype not in ('trigger'::regtype, 'event_trigger'::regtype)
  and has_function_privilege('anon', p.oid, 'execute')
  and p.proname not in ('fn_platform_initialized', 'fn_session_must_change_password', 'fn_pre_request_guard')
order by 1;

-- B7. [multi-organization] Write policies on SHARED platform tables that do not require a confirmed System
--     Administrator. These tables have no organization column, so any tenant who passes the check writes for everyone.
--     Expected on 17 Nov: city, country, state (W-02).
select tablename, policyname, cmd
from pg_policies
where schemaname = 'admin'
  and tablename in ('application', 'application_interface', 'application_module', 'privilege', 'country', 'state', 'city')
  and cmd in ('INSERT', 'UPDATE', 'DELETE', 'ALL') and policyname <> 'must_change_password_guard'
  and (coalesce(qual, '') || coalesce(with_check, '')) not ilike '%fn_is_confirmed_administrator%'
order by 1, 2;

-- B8. [W-02 trigger] Does the helper behind B7 still use the legacy numeric user id? TRUE = W-02 stays latent.
--     If this turns FALSE while B7 still returns rows, W-02 becomes LIVE: escalate.
select pg_get_functiondef('admin.fn_has_any_interface_privilege(text[],text)'::regprocedure) ilike '%ur.user_id, ur.organization_id%'
       as still_uses_legacy_user_id;

-- B9. [role -> interface] Organization-owned roles holding platform-only or shared reference-data interfaces.
--     Expected on 17 Nov: CREATE001 and ROLL001 in organization 180 (W-09).
select r.role_code, r.organization_id, ai.interface_code, string_agg(pr.privilege_code, ',' order by pr.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r using (role_id)
join admin.application_interface ai using (interface_id)
join admin.privilege pr using (privilege_id)
where rip.status and r.organization_id is not null and r.role_code <> 'PLATFORM_ADMINISTRATOR'
  and ai.interface_code = any (admin.fn_org_admin_excluded_interfaces() || array['COUNTRIES', 'STATES', 'CITIES'])
  and pr.privilege_code <> 'READ'
group by 1, 2, 3 order by 1, 3;

-- B10. [state report] Who holds the administrative roles, and where. Watch for movement in DTS_CORE_ADMIN (W-10),
--      HRADMIN (W-11), and any tenant holder of ADMIN or PLATFORM_ADMINISTRATOR (should never happen).
select r.role_code,
       case when ur.organization_id = admin.fn_provider_organization_id() then 'provider organization' else 'tenant organization' end as where_held,
       count(distinct ur.auth_user_id) as holders, count(distinct ur.organization_id) as organizations
from admin.user_role ur join admin.role r using (role_id)
where ur.status and r.role_code in ('ADMIN', 'PLATFORM_ADMINISTRATOR', 'ORG_ADMIN', 'DTS_CORE_ADMIN', 'HRADMIN', 'WFO_ADMIN', 'MFIN_ADMIN', 'ATS_ADMIN', 'PAYROLL_ADMIN')
group by 1, 2 order by 1, 2;

-- B11. [state report] W-01: the organization-admin self-edit bypass. TRUE in every row = still live.
select p.proname, pg_get_functiondef(p.oid) ilike '%fn_caller_is_org_admin%' as org_admin_may_edit_own_record
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'wfo' and p.proname in ('fn_employee_compensation_save', 'fn_wfo_save_employee_tax_profile',
  'fn_wfo_save_employee_bank_account', 'fn_benefit_enrollment_save', 'fn_set_employee_legal_entity')
order by 1;

-- B12. [isolation] PERMISSIVE storage write policies open to every signed-in user without an organization or
--      administrator test. (Restrictive policies only narrow access and are skipped.)
--      Expected on 17 Nov: "authenticated can manage druthion branding assets" on application-logos,
--      application-watermarks, country-flags (SEC-004 / W-06).
select policyname, cmd, roles::text
from pg_policies
where schemaname = 'storage' and tablename = 'objects' and permissive = 'PERMISSIVE' and policyname <> 'must_change_password_guard'
  and roles::text in ('{authenticated}', '{public}') and cmd in ('ALL', 'INSERT', 'UPDATE', 'DELETE')
  and (coalesce(qual, '') || coalesce(with_check, '')) !~* '(fn_is_confirmed_administrator|organization|fn_can_|fn_has_|auth\.uid|foldername|fn_tax_form|fn_document|fn_session)';

-- B13. [multi-organization] Views reachable by the API roles that run with their owner's rights (no
--      security_invoker). The owner (postgres) bypasses RLS, so a view with no organization filter shows every tenant.
--      Expected on 17 Nov: mfin.v_posting_batch_totals -- no filter, every organization's posting batches (W-13).
select n.nspname || '.' || c.relname as view_name, pg_get_userbyid(c.relowner) as owner,
       pg_get_viewdef(c.oid, true) ilike '%fn_caller_organization_id%' as filters_by_active_org
from pg_class c join pg_namespace n on n.oid = c.relnamespace
where c.relkind = 'v' and n.nspname in ('admin', 'wfo', 'mfin', 'ats')
  and not coalesce(c.reloptions::text ilike '%security_invoker=true%', false)
  and (has_table_privilege('anon', c.oid, 'SELECT') or has_table_privilege('authenticated', c.oid, 'SELECT'))
order by 1;

-- B15. [role -> interface] Organization-scoped tables whose read policy is USING (true). The restrictive
--      active-organization guard still keeps other tenants out, but inside the organization ANY member can read,
--      whatever their grants. Expected on 17 Nov: mfin.audit_event, mfin.operation_log, mfin.posting_batch_review (W-14).
select p.schemaname || '.' || p.tablename as table_name, p.policyname,
       exists (select 1 from pg_policies g where g.schemaname = p.schemaname and g.tablename = p.tablename
                and g.permissive = 'RESTRICTIVE' and coalesce(g.qual, '') ilike '%fn_caller_organization_id%') as active_org_guard
from pg_policies p
where p.schemaname in ('admin', 'wfo', 'mfin', 'ats') and p.permissive = 'PERMISSIVE' and p.cmd in ('SELECT', 'ALL')
  and regexp_replace(coalesce(p.qual, ''), '\s', '', 'g') in ('true', '(true)')
  and exists (select 1 from information_schema.columns c where c.table_schema = p.schemaname and c.table_name = p.tablename and c.column_name = 'organization_id')
order by 1;

-- B14. [drift] Migrations applied after a date. Every version must map to a file in a branch, either
--      supabase/migrations/<version>_<name>.sql or supabase/ats-adoption/NN_<name>_PROPOSED.sql. Change the date.
select version, name
from supabase_migrations.schema_migrations
where version > '20261117'
order by version;

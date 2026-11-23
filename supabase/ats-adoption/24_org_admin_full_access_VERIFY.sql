-- READ-ONLY. Verify file 24 on the live project after you applied it. Every "must be empty" query returns zero rows when the rule holds.
-- Run each statement in the Supabase SQL Editor. Nothing here writes.

-- 0. what was applied
select version, name from supabase_migrations.schema_migrations where version = '20261031100000';
select kind, count(*) from app_audit.org_admin_access_log group by kind order by kind;   -- rows added or repaired by file 24

-- 1. the exclusions and the derived sets (print them, they are the whole rule)
select admin.fn_org_admin_excluded_role_codes() as excluded_role_codes, admin.fn_org_admin_excluded_interfaces() as org_admin_excluded_interfaces,
       admin.fn_full_access_expansion_codes() as full_access_expands_to;
select p.privilege_code as privilege_in_the_protected_set from admin.fn_org_admin_privilege_ids() i join admin.privilege p using (privilege_id) order by 1;
select role_code, application_id, is_org_admin_role from admin.fn_org_admin_protected_roles() order by role_code;

-- 2. MUST BE EMPTY: for every protected role, active interfaces of its own application with a missing privilege
select r.role_code, ai.interface_code, p.privilege_code as missing_privilege
from admin.fn_org_admin_target_grants() t
join admin.role r on r.role_id = t.role_id join admin.application_interface ai on ai.interface_id = t.interface_id join admin.privilege p on p.privilege_id = t.privilege_id
where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id and x.privilege_id = t.privilege_id and x.effect = 'ALLOW' and x.status)
order by 1, 2, 3;

-- 3. MUST BE EMPTY: active org admins missing the default administrator role of an application their organization has
select a.organization_id, a.auth_user_id, r.role_code as missing_default_admin_role
from admin.fn_org_admin_active_admins() a
join admin.fn_org_admin_protected_roles() pr on not pr.is_org_admin_role
join admin.role r on r.role_id = pr.role_id
where exists (select 1 from admin.organization_application oa where oa.organization_id = a.organization_id and oa.application_id = pr.application_id and oa.status)
  and not exists (select 1 from admin.user_role ur where ur.auth_user_id = a.auth_user_id and ur.organization_id = a.organization_id and ur.role_id = pr.role_id and ur.status);

-- 4. MUST BE EMPTY: holders of a protected role missing per-interface user_role rows (only where the module and the application are active)
select w.organization_id, w.auth_user_id, r.role_code, ai.interface_code as missing_user_role_row
from admin.fn_org_admin_who() w
join admin.role r on r.role_id = w.role_id
join admin.fn_org_admin_covered_interfaces() ci on ci.role_id = w.role_id
join admin.application_interface ai on ai.interface_id = ci.interface_id
join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
join admin.organization_application oa on oa.organization_id = w.organization_id and oa.application_id = ai.application_id and oa.status
where admin.fn_is_valid_user_role_assignment(w.auth_user_id, w.role_id, w.organization_id, ai.application_id, ai.module_id, ai.interface_id)
  and not exists (select 1 from admin.user_role x where x.auth_user_id = w.auth_user_id and x.organization_id = w.organization_id and x.role_id = w.role_id and x.interface_id = ai.interface_id and x.status);

-- 5. the eight payroll privileges for an org admin on interface 153 (MFIN_MONTHLY_PAYROLL). Replace the uuid with a real org admin of an MFIN organization.
-- CREATE, READ, UPDATE, DELETE and APPROVE come from FULL_ACCESS; PUBLISH, DOWNLOAD and EXPORT are explicit rows. Expect all 8 true (IMPORT is not a payroll privilege).
select pr.privilege_code,
       exists (select 1 from admin.fn_effective_interface_privileges('00000000-0000-0000-0000-000000000000'::uuid, 181) e
               join admin.application_interface ai on ai.interface_id = e.interface_id
               where ai.interface_code = 'MFIN_MONTHLY_PAYROLL' and e.privilege_id = pr.privilege_id) as held
from admin.privilege pr where pr.privilege_code in ('CREATE','READ','UPDATE','DELETE','APPROVE','PUBLISH','DOWNLOAD','EXPORT') order by 1;

-- 6. a brand-new organization, right after onboarding: change the number. One row per org admin per protected role with how many of that role's screens the person holds.
with params as (select 181::bigint as org_id)
select a.auth_user_id, r.role_code,
       count(distinct ci.interface_id) as screens_expected,
       count(distinct ur.interface_id) filter (where ur.status) as screens_held
from params p
join admin.fn_org_admin_active_admins(p.org_id) a on true
join admin.fn_org_admin_protected_roles() pr on exists (select 1 from admin.organization_application oa where oa.organization_id = p.org_id and oa.application_id = pr.application_id and oa.status)
join admin.role r on r.role_id = pr.role_id
join admin.fn_org_admin_covered_interfaces(pr.role_id) ci on true
left join admin.user_role ur on ur.auth_user_id = a.auth_user_id and ur.organization_id = p.org_id and ur.role_id = pr.role_id and ur.interface_id = ci.interface_id
group by a.auth_user_id, r.role_code order by 1, 2;   -- screens_held should equal screens_expected on every row (modules that are inactive are the only legitimate difference)

-- 7. PAYROLL_ADMIN
select role_code, org_assignable, (select count(*) from admin.organization_role orr where orr.role_id = r.role_id and orr.status) as organizations_enabled
from admin.role r where role_code = 'PAYROLL_ADMIN';

-- 8. the nine automation triggers exist; nothing internal is client-callable
select tgname from pg_trigger where tgname like 'trg\_org\_admin\_access\_on\_%' and not tgisinternal order by 1;   -- 9 rows
select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and (p.proname like 'fn\_org\_admin\_%' or p.proname = 'fn_full_access_expansion_codes')
  and (has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'));   -- must be empty

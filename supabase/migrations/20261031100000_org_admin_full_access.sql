-- REVIEW -- NOT APPLIED. Payroll build, file 24: ORGANIZATION ADMIN FULL ACCESS, AUTOMATIC.
-- Records itself in supabase_migrations.schema_migrations as 20261031100000 (name org_admin_full_access). Safe to run twice: the second run changes nothing.
--
-- THE OWNER'S RULE (31 Oct 2026; it overrides every older doc)
--   The organization admin is the head of the organization and has full access to every screen of that organization. It is automatic.
--   Every new screen (interface), every new privilege and every new role must reach organization admins with no manual step.
--   Organization admins get payroll through MFIN_ADMIN, the MFIN default administrator role. File 26 (the lock) makes the rule permanent.
--
-- WHAT "ORGANIZATION ADMIN" MEANS HERE
--   A person who holds ORG_ADMIN (role code, global, application ROOT) in an organization, with an active organization membership and an
--   active account. ORG_ADMIN is NOT the same as DTS_CORE_ADMIN (the root, one person per organization): DTS_CORE_ADMIN is excluded on
--   purpose and is never given to org admins (admin.fn_org_admin_excluded_role_codes below is the one place that says so).
--
-- PROTECTED ROLES (computed, never hard-coded by id)
--   1. ORG_ADMIN, for its own application's screens.
--   2. The default administrator role of every business application, read from admin.application.default_admin_role_code.
--      Today MFIN_ADMIN, WFO_ADMIN, DRUTHIAI_ADMIN. A future application is covered the moment its default_admin_role_code is set.
--   Each protected role holds, on every ACTIVE interface of its OWN application, FULL_ACCESS plus every active privilege that FULL_ACCESS
--   does not expand to (PUBLISH, DOWNLOAD, IMPORT, EXPORT today; production's FULL_ACCESS already covers CREATE, READ, UPDATE, DELETE and APPROVE), as explicit
--   ALLOW rows. The privilege check has no administrator bypass, so those privileges need real rows. The expansion set is read from the body of admin.fn_effective_interface_privileges
--   (admin.fn_full_access_expansion_codes), not typed in here, so a privilege added later is picked up by itself. Roles are looked up by code.
--
-- EXCLUSIONS (ORG_ADMIN only; one list: admin.fn_org_admin_excluded_interfaces). Classified from each screen's service and tables:
--   PRIVILEGES, APPLICATION_INTERFACES, APPLICATION_MODULES, APPLICATIONS  global platform catalogs. One set of rows shared by every
--                                                                          organization; the privilege check is per organization but the data is not.
--   ROLE_INTERFACES                                                        edits the grants of GLOBAL roles, which every organization shares.
--   FOUNDATION (interface 136)                                             no screen in the app and no organization-scoped table behind it; it cannot
--                                                                          be proven organization-scoped, so it stays excluded. [UNVERIFIED: no live read]
--   NOT excluded: USER_CREATION_REQUESTS (interface 21). Its rows carry requested_organization_id, its list is scoped to the active
--   organization and its row policy shows a non-root person only the requests they made or manage; approval stays confirmed-System-
--   Administrator only inside fn_approve_user_creation_request. So org admins gain create/read on their own organization's requests.
--   MFIN_ADMIN, WFO_ADMIN and DRUTHIAI_ADMIN have no exclusions: their screens are organization data.
--
-- WHY ORG ADMINS NEED NO ROLE ASSIGNMENT FOR A NEW ROLE
--   They already hold every screen of the organization through ORG_ADMIN and the default administrator roles. A new global role that is
--   org_assignable is enabled for every organization by the existing trigger trg_sync_global_role_enablement; a new role never needs to be
--   handed to an organization admin to reach a screen.
--
-- MECHANISM (every function is SECURITY DEFINER with a fixed search_path and INTERNAL: no execute for public, anon, authenticated)
--   admin.fn_org_admin_apply(role, interface, privilege, organization) inserts the grant rows AND materializes the per-interface
--   admin.user_role rows for the current holders, without auth.uid(). It mirrors the INSERT that admin.fn_assign_access makes (same joins:
--   active module, application, organization_application, role_application, and admin.fn_is_valid_user_role_assignment). It only adds rows
--   (and repairs a DENY or disabled grant row of a protected role back to ALLOW); it never deletes.
--   AFTER triggers call it: a new or re-activated interface; a new or re-activated privilege; an application whose default_admin_role_code is
--   set; a new or re-activated global role; an application provisioned to an organization; a new ORG_ADMIN assignment or membership.
--   The triggers FAIL SOFT: an error is raised as a WARNING and the transaction that fired them is NOT aborted, because an error here must not
--   be able to break onboarding or a screen registration. The backfill below is NOT soft; and the VERIFY file finds any gap.
--
-- ORGANIZATION CREATION AND APPLICATION GRANT PATHS (audited in the repo, 31 Oct 2026; live bodies were not read)
--   fn_onboard_organization, fn_provision_organization, fn_complete_organization_setup  end in fn_grant_application_admin_access_core.
--   fn_create_tenant_organization, fn_provider_create_organization, fn_create_descendant_organization  never call it.
--   Adding an application to an existing organization is TWO client calls: fn_save_organization_application, then (separately, from the browser)
--   fn_grant_application_admin_access; if the second never happens the org admin has no administrator role for the new application.
--   Decision: no live function body is patched here (an md5 drift guard needs the live body, which this session could not read, and a
--   wrong guess would break onboarding). The triggers above cover every path, including a path added later, at the table level.
--
-- PAYROLL (f)
--   With the grants above MFIN_ADMIN gets interface 153 (MFIN_MONTHLY_PAYROLL) and the two WFO screens it lacks (WFO_MY_TASK, WFO_MY_LEAVE).
--   PAYROLL_ADMIN becomes org_assignable and is enabled for every MFIN organization; it stays the role for payroll staff who are not admins.
--   WFO_MY_PAYSLIPS is not touched. If the PAYROLL_ADMIN step is refused by the live role-scope guard it is skipped with a WARNING and reported.
--
-- DISCLOSURE (g). Figures below are from the 31 Oct 2026 production facts; run 24_org_admin_full_access_PREVIEW_READONLY.sql for exact numbers.
--   Target rows per active interface: 5 (FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT, EXPORT). APPROVE is covered by FULL_ACCESS on production, so it gets no row.
--   MFIN_ADMIN    50 interfaces -> 250 rows; holds 68 of them today (FULL_ACCESS 49, DOWNLOAD 10, IMPORT 9; its 1 APPROVE row stays) -> about +182.
--   WFO_ADMIN     58 interfaces -> 290 rows; today's count was not given; PREVIEW prints it.
--   DRUTHIAI_ADMIN 1 interface  -> 5 rows.
--   ORG_ADMIN     19 interfaces (25 minus the 6 exclusions) -> 95 rows; its 52 explicit CRUD rows stay untouched      -> about +95.
--   Screens where organization admins GAIN a privilege they do not have today (through MFIN_ADMIN, 50 screens):
--     PUBLISH on 50, EXPORT on 50, DOWNLOAD on 40 more, IMPORT on 41 more; APPROVE is already effective through FULL_ACCESS on the 49 screens it holds and arrives on payroll (153) the same way. DELETE: none new on MFIN (FULL_ACCESS already
--     expands to it). Through ORG_ADMIN on the platform screens: DELETE on 17 more (2 today of 19), CREATE and UPDATE on 3 more each,
--     plus APPROVE (through FULL_ACCESS), PUBLISH, DOWNLOAD, IMPORT, EXPORT on all 19. WFO_ADMIN: same pattern on its 58 screens, exact counts in PREVIEW.
--   Approval flows that check a privilege which org admins did not hold and now do:
--     APPROVE: MFIN_MONTHLY_PAYROLL (payroll approve), MFIN_ACC_BANK_RECON (bank reconciliation), MFIN_ADM_IMPORT (import approval),
--     WFO_HR_LIFECYCLE / WFO_HR_ONBOARDING / WFO_HR_OFFBOARDING (lifecycle), WFO_TEAM_TIMESHEET, WFO_HR_TIMESHEET, WFO_HR_DOC_COMPLIANCE,
--     WFO_CFG_PROCESS_TEMPLATE, WFO_ATS_OFFER.  PUBLISH / EXPORT: MFIN_MONTHLY_PAYROLL.  IMPORT: MFIN_ADM_IMPORT, MFIN_ACC_JOURNAL and the import centre.
--     Every maker-checker rule that compares the approver with the creator is inside the functions and is unchanged: an admin who generated
--     a payroll run still cannot approve it; a new organization has ONE admin, so a second MFIN_ADMIN or PAYROLL_ADMIN person is needed.
--   Organizations whose MFIN administrators will see the Payroll module (empty until payroll is set up): 178, 179, 180, 181, 220, 221, 224.
--   Audit finding fixed by the backfill: an org admin in org 180 lacks DRUTHIAI_ADMIN although the organization has Dhruti.ai.
--
-- NOT VERIFIED (no live read in this session): the live bodies of fn_assign_access / fn_is_valid_user_role_assignment / fn_protect_role_scope,
--   the triggers that exist on admin.user_role, whether admin.user_role.assigned_by_auth_user_id is nullable (checked below), and RLS on the
--   tables written. The preflight prints the user_role triggers; the whole file is one transaction and rolls back on any hard error.

begin;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- PREFLIGHT (named errors, nothing changed on failure)
-- ---------------------------------------------------------------------------------------------------------------------------------
do $preflight$
declare
  v_missing text[] := '{}';
  v_t text;
  v_exp text[];
  v_trg text;
begin
  foreach v_t in array array['admin.application','admin.application_module','admin.application_interface','admin.privilege','admin.role','admin.role_application',
    'admin.role_interface_privilege','admin.user_role','admin.user_organization','admin.organization','admin.organization_application','admin.organization_role',
    'supabase_migrations.schema_migrations'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then raise exception 'ORG_ADMIN_ACCESS_DRIFT: missing table(s) %. Nothing was changed.', v_missing; end if;

  foreach v_t in array array['admin.fn_effective_interface_privileges(uuid,bigint)','admin.fn_is_valid_user_role_assignment(uuid,bigint,bigint,bigint,bigint,bigint)',
    'admin.fn_auth_user_is_active(uuid)'] loop
    if to_regprocedure(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then raise exception 'ORG_ADMIN_ACCESS_DRIFT: missing function(s) %. Nothing was changed.', v_missing; end if;

  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'application' and column_name = 'default_admin_role_code') then
    raise exception 'ORG_ADMIN_ACCESS_DRIFT: admin.application.default_admin_role_code is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'org_assignable') then
    raise exception 'ORG_ADMIN_ACCESS_DRIFT: admin.role.org_assignable is missing. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'user_role' and column_name = 'assigned_by_auth_user_id' and is_nullable = 'NO') then
    raise exception 'ORG_ADMIN_ACCESS_DRIFT: admin.user_role.assigned_by_auth_user_id is NOT NULL, so rows cannot be materialized without a session. Nothing was changed.';
  end if;
  if (select count(*) from admin.role where role_code = 'ORG_ADMIN' and organization_id is null and status) <> 1 then
    raise exception 'ORG_ADMIN_ACCESS_DRIFT: expected exactly one active global ORG_ADMIN role. Nothing was changed.';
  end if;
  -- the FULL_ACCESS expansion read from the live function body: the list in the FULL_ACCESS branch (production, 31 Oct 2026: CREATE, READ, UPDATE, DELETE and
  -- APPROVE). It must contain at least the four CRUD codes and must never contain FULL_ACCESS itself; the exact set is printed for your review. It is NOT
  -- compared with a fixed list: the function reads it again every time, so a later change to the expansion is picked up by itself.
  select array_agg(c order by c) into v_exp from (
    select regexp_replace(x, '[''"\s]', '', 'g') as c
    from unnest(string_to_array(coalesce(
      (regexp_match(pg_get_functiondef('admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure), 'cp\.privilege_code\s+in\s*\(([^)]*)\)\s*where\s+p\.privilege_code\s*=\s*''FULL_ACCESS''', 'i'))[1],
      (regexp_match(pg_get_functiondef('admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure), 'cp\.privilege_code\s+in\s*\(([^)]*)\)', 'i'))[1]), ',')) x) s;
  v_exp := coalesce(v_exp, '{}');
  if not (v_exp @> array['CREATE','DELETE','READ','UPDATE']) or v_exp && array['FULL_ACCESS'] then
    raise exception 'ORG_ADMIN_ACCESS_DRIFT: the FULL_ACCESS expansion read from admin.fn_effective_interface_privileges is %, which is not a CRUD-containing list. Nothing was changed.', v_exp;
  end if;
  raise notice 'FULL_ACCESS expands to: %', v_exp;
  select string_agg(tgname, ', ' order by tgname) into v_trg from pg_trigger where tgrelid = 'admin.user_role'::regclass and not tgisinternal;
  raise notice 'Preflight passed. Existing triggers on admin.user_role (for your review): %', coalesce(v_trg, '(none)');
end $preflight$;

-- The log of every row this file creates or repairs, so the rollback removes exactly those and nothing else.
create table if not exists app_audit.org_admin_access_log (
  log_id bigserial primary key,
  kind text not null,
  key jsonb not null,
  prev jsonb,
  created_at timestamptz not null default now()
);
alter table app_audit.org_admin_access_log enable row level security;
revoke all on app_audit.org_admin_access_log from public, anon, authenticated;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- THE TWO LISTS (the only places that name exceptions)
-- ---------------------------------------------------------------------------------------------------------------------------------
create or replace function admin.fn_org_admin_excluded_role_codes() returns text[]
language sql immutable security definer set search_path = admin, pg_temp as $$
  -- The root role of the platform. One person per organization; it is NOT given to organization admins.
  select array['DTS_CORE_ADMIN']::text[]
$$;

create or replace function admin.fn_org_admin_excluded_interfaces() returns text[]
language sql immutable security definer set search_path = admin, pg_temp as $$
  -- ORG_ADMIN only. Global platform-catalog screens: their data is shared by every organization, so a per-organization grant would be
  -- a cross-organization grant. See the file header for the classification of each one.
  select array['PRIVILEGES','ROLE_INTERFACES','APPLICATION_INTERFACES','APPLICATION_MODULES','APPLICATIONS','FOUNDATION']::text[]
$$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- DERIVED SETS
-- ---------------------------------------------------------------------------------------------------------------------------------
-- The codes FULL_ACCESS expands to, read from the body of the live effective-privilege function (first "privilege_code in (...)" list).
create or replace function admin.fn_full_access_expansion_codes() returns text[]
language plpgsql stable security definer set search_path = admin, pg_temp as $$
declare v_def text; v_list text; v_codes text[];
begin
  v_def := pg_get_functiondef('admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure);
  -- the list in the FULL_ACCESS branch ("join privilege cp on cp.privilege_code in (...) where p.privilege_code = 'FULL_ACCESS'"); if the function is ever
  -- reshaped, the first such list is used. Either way an over-read only adds explicit rows for a privilege that is already effective: it never removes one.
  v_list := coalesce((regexp_match(v_def, 'cp\.privilege_code\s+in\s*\(([^)]*)\)\s*where\s+p\.privilege_code\s*=\s*''FULL_ACCESS''', 'i'))[1], (regexp_match(v_def, 'cp\.privilege_code\s+in\s*\(([^)]*)\)', 'i'))[1]);
  select array_agg(regexp_replace(x, '[''"\s]', '', 'g')) into v_codes from unnest(string_to_array(v_list, ',')) x;
  if v_codes is null or cardinality(v_codes) = 0 then
    raise exception 'ORG_ADMIN_ACCESS_DRIFT: cannot read the FULL_ACCESS expansion from admin.fn_effective_interface_privileges.';
  end if;
  return v_codes;
end $$;

-- FULL_ACCESS plus every active privilege FULL_ACCESS does not expand to.
create or replace function admin.fn_org_admin_privilege_ids() returns table(privilege_id bigint)
language sql stable security definer set search_path = admin, pg_temp as $$
  select p.privilege_id from admin.privilege p
  where p.status and (p.privilege_code = 'FULL_ACCESS' or p.privilege_code <> all (admin.fn_full_access_expansion_codes()))
$$;

-- Protected roles: ORG_ADMIN plus the default administrator role of every business application.
create or replace function admin.fn_org_admin_protected_roles() returns table(role_id bigint, role_code text, application_id bigint, is_org_admin_role boolean)
language sql stable security definer set search_path = admin, pg_temp as $$
  select r.role_id, r.role_code::text, r.application_id, (r.role_code = 'ORG_ADMIN')
  from admin.role r
  where r.organization_id is null and r.status and r.application_id is not null
    and (r.role_code = 'ORG_ADMIN'
         or exists (select 1 from admin.application a
                    where a.status and a.application_id = r.application_id and a.default_admin_role_code = r.role_code
                      and r.role_code <> all (admin.fn_org_admin_excluded_role_codes())))
$$;

-- Is this role code (global) a protected one, regardless of the role row's own status? Used by the lock in file 26.
create or replace function admin.fn_org_admin_is_protected_code(p_role_code text, p_application_id bigint) returns boolean
language sql stable security definer set search_path = admin, pg_temp as $$
  select p_role_code = 'ORG_ADMIN'
      or (p_role_code is not null and p_role_code <> all (admin.fn_org_admin_excluded_role_codes())
          and exists (select 1 from admin.application a where a.application_id = p_application_id and a.default_admin_role_code = p_role_code))
$$;

-- Active interfaces of each protected role's OWN application (ORG_ADMIN: minus the exclusions).
create or replace function admin.fn_org_admin_covered_interfaces(p_role_id bigint default null)
returns table(role_id bigint, interface_id bigint, application_id bigint, module_id bigint)
language sql stable security definer set search_path = admin, pg_temp as $$
  select pr.role_id, ai.interface_id, ai.application_id, ai.module_id
  from admin.fn_org_admin_protected_roles() pr
  join admin.application_interface ai on ai.application_id = pr.application_id and ai.status
  where (p_role_id is null or pr.role_id = p_role_id)
    and not (pr.is_org_admin_role and ai.interface_code = any (admin.fn_org_admin_excluded_interfaces()))
$$;

-- The grant rows every protected role must hold: covered interface x privilege set. Optional narrowing for the triggers.
create or replace function admin.fn_org_admin_target_grants(p_role_id bigint default null, p_interface_id bigint default null, p_privilege_id bigint default null)
returns table(role_id bigint, interface_id bigint, privilege_id bigint)
language sql stable security definer set search_path = admin, pg_temp as $$
  select ci.role_id, ci.interface_id, pv.privilege_id
  from admin.fn_org_admin_covered_interfaces(p_role_id) ci
  cross join admin.fn_org_admin_privilege_ids() pv
  where (p_interface_id is null or ci.interface_id = p_interface_id)
    and (p_privilege_id is null or pv.privilege_id = p_privilege_id)
$$;

-- Active organization admins: ORG_ADMIN holder, active membership, active account, active organization.
create or replace function admin.fn_org_admin_active_admins(p_organization_id bigint default null) returns table(auth_user_id uuid, organization_id bigint)
language sql stable security definer set search_path = admin, pg_temp as $$
  select distinct ur.auth_user_id, ur.organization_id
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
  join admin.user_organization uo on uo.auth_user_id = ur.auth_user_id and uo.organization_id = ur.organization_id and uo.status
  join admin.organization o on o.organization_id = ur.organization_id and o.status
  where ur.status and admin.fn_auth_user_is_active(ur.auth_user_id)
    and (p_organization_id is null or ur.organization_id = p_organization_id)
$$;

-- Who must hold the protected role: every current holder of it, and every active org admin for each business application the organization has.
create or replace function admin.fn_org_admin_who(p_role_id bigint default null, p_organization_id bigint default null)
returns table(auth_user_id uuid, organization_id bigint, role_id bigint, is_org_admin_person boolean)
language sql stable security definer set search_path = admin, pg_temp as $$
  select ur.auth_user_id, ur.organization_id, ur.role_id, false
  from admin.user_role ur join admin.fn_org_admin_protected_roles() pr on pr.role_id = ur.role_id
  where ur.status and (p_role_id is null or ur.role_id = p_role_id) and (p_organization_id is null or ur.organization_id = p_organization_id)
  union
  select a.auth_user_id, a.organization_id, pr.role_id, true
  from admin.fn_org_admin_active_admins(p_organization_id) a
  join admin.fn_org_admin_protected_roles() pr on not pr.is_org_admin_role
  where (p_role_id is null or pr.role_id = p_role_id)
    and exists (select 1 from admin.organization_application oa where oa.organization_id = a.organization_id and oa.application_id = pr.application_id and oa.status)
$$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- THE INTERNAL SYNC. No auth.uid() needed. Adds only; never deletes.
-- ---------------------------------------------------------------------------------------------------------------------------------
create or replace function admin.fn_org_admin_apply(p_role_id bigint default null, p_interface_id bigint default null, p_privilege_id bigint default null, p_organization_id bigint default null)
returns jsonb
language plpgsql security definer set search_path = admin, pg_temp as $$
declare
  v_repaired int := 0; v_grants int := 0; v_roleapps int := 0; v_orgroles int := 0; v_reactivated int := 0; v_rows int := 0;
begin
  perform pg_advisory_xact_lock(hashtextextended('admin.org_admin_apply', 0));

  -- 1. Grants. A DENY or disabled row on a key a protected role must hold is turned back to ALLOW (its previous state is logged); a missing key is inserted.
  insert into app_audit.org_admin_access_log (kind, key, prev)
  select 'rip_repaired', jsonb_build_object('role_id', rip.role_id, 'interface_id', rip.interface_id, 'privilege_id', rip.privilege_id),
         jsonb_build_object('effect', rip.effect, 'status', rip.status)
  from admin.role_interface_privilege rip
  join admin.fn_org_admin_target_grants(p_role_id, p_interface_id, p_privilege_id) t
    on rip.role_id = t.role_id and rip.interface_id = t.interface_id and rip.privilege_id = t.privilege_id
  where (rip.effect is distinct from 'ALLOW' or rip.status is distinct from true);
  update admin.role_interface_privilege rip set effect = 'ALLOW', status = true
  from admin.fn_org_admin_target_grants(p_role_id, p_interface_id, p_privilege_id) t
  where rip.role_id = t.role_id and rip.interface_id = t.interface_id and rip.privilege_id = t.privilege_id
    and (rip.effect is distinct from 'ALLOW' or rip.status is distinct from true);
  get diagnostics v_repaired = row_count;

  with ins as (
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select t.role_id, t.interface_id, t.privilege_id, 'ALLOW', true
    from admin.fn_org_admin_target_grants(p_role_id, p_interface_id, p_privilege_id) t
    where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id and x.privilege_id = t.privilege_id)
    returning role_id, interface_id, privilege_id)
  insert into app_audit.org_admin_access_log (kind, key, prev)
  select 'rip_added', jsonb_build_object('role_id', role_id, 'interface_id', interface_id, 'privilege_id', privilege_id), null from ins;
  get diagnostics v_grants = row_count;

  -- 2. The role must be authorized for its own application and enabled in every organization that has the application.
  if p_interface_id is null and p_privilege_id is null then
    insert into app_audit.org_admin_access_log (kind, key, prev)
    select 'role_application_repaired', jsonb_build_object('role_id', ra.role_id, 'application_id', ra.application_id), jsonb_build_object('status', ra.status)
    from admin.role_application ra join admin.fn_org_admin_protected_roles() pr on ra.role_id = pr.role_id and ra.application_id = pr.application_id
    where not ra.status and (p_role_id is null or pr.role_id = p_role_id);
    update admin.role_application ra set status = true
    from admin.fn_org_admin_protected_roles() pr
    where ra.role_id = pr.role_id and ra.application_id = pr.application_id and not ra.status and (p_role_id is null or pr.role_id = p_role_id);
    with ins as (
      insert into admin.role_application (role_id, application_id, status)
      select pr.role_id, pr.application_id, true from admin.fn_org_admin_protected_roles() pr
      where (p_role_id is null or pr.role_id = p_role_id)
        and not exists (select 1 from admin.role_application x where x.role_id = pr.role_id and x.application_id = pr.application_id)
      returning role_id, application_id)
    insert into app_audit.org_admin_access_log (kind, key, prev) select 'role_application_added', jsonb_build_object('role_id', role_id, 'application_id', application_id), null from ins;
    get diagnostics v_roleapps = row_count;

    insert into app_audit.org_admin_access_log (kind, key, prev)
    select 'organization_role_repaired', jsonb_build_object('organization_id', orr.organization_id, 'role_id', orr.role_id), jsonb_build_object('status', orr.status)
    from admin.organization_role orr join admin.fn_org_admin_protected_roles() pr on orr.role_id = pr.role_id
    where not pr.is_org_admin_role and not orr.status and (p_role_id is null or pr.role_id = p_role_id) and (p_organization_id is null or orr.organization_id = p_organization_id)
      and exists (select 1 from admin.organization_application oa where oa.organization_id = orr.organization_id and oa.application_id = pr.application_id and oa.status);
    update admin.organization_role orr set status = true
    from admin.fn_org_admin_protected_roles() pr
    where orr.role_id = pr.role_id and not pr.is_org_admin_role and not orr.status
      and (p_role_id is null or pr.role_id = p_role_id) and (p_organization_id is null or orr.organization_id = p_organization_id)
      and exists (select 1 from admin.organization_application oa where oa.organization_id = orr.organization_id and oa.application_id = pr.application_id and oa.status);
    with ins as (
      insert into admin.organization_role (organization_id, role_id, status)
      select o.organization_id, pr.role_id, true
      from admin.fn_org_admin_protected_roles() pr
      join admin.organization o on o.status
      where not pr.is_org_admin_role and (p_role_id is null or pr.role_id = p_role_id) and (p_organization_id is null or o.organization_id = p_organization_id)
        and exists (select 1 from admin.organization_application oa where oa.organization_id = o.organization_id and oa.application_id = pr.application_id and oa.status)
        and not exists (select 1 from admin.organization_role x where x.organization_id = o.organization_id and x.role_id = pr.role_id)
      returning organization_id, role_id)
    insert into app_audit.org_admin_access_log (kind, key, prev) select 'organization_role_added', jsonb_build_object('organization_id', organization_id, 'role_id', role_id), null from ins;
    get diagnostics v_orgroles = row_count;
  end if;

  -- 3. A disabled per-interface row of an ACTIVE org admin on a protected default administrator role is switched back on.
  insert into app_audit.org_admin_access_log (kind, key, prev)
  select 'user_role_reactivated', jsonb_build_object('auth_user_id', ur.auth_user_id, 'organization_id', ur.organization_id, 'role_id', ur.role_id, 'interface_id', ur.interface_id), jsonb_build_object('status', false)
  from admin.user_role ur
  join admin.fn_org_admin_who(p_role_id, p_organization_id) w on ur.auth_user_id = w.auth_user_id and ur.organization_id = w.organization_id and ur.role_id = w.role_id
  join admin.fn_org_admin_covered_interfaces(p_role_id) ci on ci.role_id = w.role_id and ci.interface_id = ur.interface_id
  where w.is_org_admin_person and not ur.status and (p_interface_id is null or ci.interface_id = p_interface_id);
  update admin.user_role ur set status = true
  from admin.fn_org_admin_who(p_role_id, p_organization_id) w
  join admin.fn_org_admin_covered_interfaces(p_role_id) ci on ci.role_id = w.role_id
  where w.is_org_admin_person and ur.auth_user_id = w.auth_user_id and ur.organization_id = w.organization_id and ur.role_id = w.role_id
    and ur.interface_id = ci.interface_id and not ur.status and (p_interface_id is null or ci.interface_id = p_interface_id);
  get diagnostics v_reactivated = row_count;

  -- 4. Missing per-interface rows. Same joins as admin.fn_assign_access, minus the caller checks that need a session.
  with ins as (
    insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status, assigned_by_auth_user_id)
    select distinct w.auth_user_id, w.role_id, w.organization_id, ai.application_id, ai.module_id, ai.interface_id, true, auth.uid()
    from admin.fn_org_admin_who(p_role_id, p_organization_id) w
    join admin.fn_org_admin_covered_interfaces(p_role_id) ci on ci.role_id = w.role_id
    join admin.application_interface ai on ai.interface_id = ci.interface_id
    join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
    join admin.application a on a.application_id = ai.application_id and a.status
    join admin.organization_application oa on oa.organization_id = w.organization_id and oa.application_id = ai.application_id and oa.status
    join admin.role_application ra on ra.role_id = w.role_id and ra.application_id = ai.application_id and ra.status
    where (p_interface_id is null or ai.interface_id = p_interface_id)
      and admin.fn_is_valid_user_role_assignment(w.auth_user_id, w.role_id, w.organization_id, ai.application_id, ai.module_id, ai.interface_id)
      and not exists (select 1 from admin.user_role x where x.auth_user_id = w.auth_user_id and x.organization_id = w.organization_id
                        and x.role_id = w.role_id and x.interface_id = ai.interface_id)
    returning auth_user_id, organization_id, role_id, interface_id)
  insert into app_audit.org_admin_access_log (kind, key, prev)
  select 'user_role_added', jsonb_build_object('auth_user_id', auth_user_id, 'organization_id', organization_id, 'role_id', role_id, 'interface_id', interface_id), null from ins;
  get diagnostics v_rows = row_count;

  return jsonb_build_object('grants_repaired', v_repaired, 'grants_added', v_grants, 'role_application_added', v_roleapps,
    'organization_role_added', v_orgroles, 'user_role_reactivated', v_reactivated, 'user_role_added', v_rows);
end $$;

-- A trigger-safe wrapper: never aborts the transaction that fired it.
create or replace function admin.fn_org_admin_apply_soft(p_role_id bigint default null, p_interface_id bigint default null, p_privilege_id bigint default null, p_organization_id bigint default null)
returns void language plpgsql security definer set search_path = admin, pg_temp as $$
begin
  perform admin.fn_org_admin_apply(p_role_id, p_interface_id, p_privilege_id, p_organization_id);
exception when others then
  raise warning 'ORG_ADMIN_FULL_ACCESS: automatic grant failed (SQLSTATE %): %. The change that fired it was kept; re-run admin.fn_org_admin_apply() from the SQL Editor.', sqlstate, sqlerrm;
end $$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- TRIGGERS (AFTER, fail soft, one internal function each)
-- ---------------------------------------------------------------------------------------------------------------------------------
create or replace function admin.fn_org_admin_trg_interface() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_apply_soft(null, new.interface_id, null, null); return null; end $$;
create or replace function admin.fn_org_admin_trg_privilege() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_apply_soft(null, null, new.privilege_id, null); return null; end $$;
create or replace function admin.fn_org_admin_trg_application() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_apply_soft(null, null, null, null); return null; end $$;
create or replace function admin.fn_org_admin_trg_role() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_apply_soft(new.role_id, null, null, null); return null; end $$;
create or replace function admin.fn_org_admin_trg_org_application() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
begin perform admin.fn_org_admin_apply_soft(null, null, null, new.organization_id); return null; end $$;
-- statement level, so a 25-row ORG_ADMIN assignment costs one pass
create or replace function admin.fn_org_admin_trg_user_role() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
declare v_org bigint;
begin
  for v_org in
    select distinct nt.organization_id from nt
    join admin.role r on r.role_id = nt.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
    where nt.status
  loop
    perform admin.fn_org_admin_apply_soft(null, null, null, v_org);
  end loop;
  return null;
end $$;
create or replace function admin.fn_org_admin_trg_user_organization() returns trigger language plpgsql security definer set search_path = admin, pg_temp as $$
declare v_org bigint;
begin
  for v_org in select distinct nt.organization_id from nt where nt.status loop
    perform admin.fn_org_admin_apply_soft(null, null, null, v_org);
  end loop;
  return null;
end $$;

drop trigger if exists trg_org_admin_access_on_interface on admin.application_interface;
create trigger trg_org_admin_access_on_interface after insert or update of status, application_id, module_id on admin.application_interface
  for each row when (new.status) execute function admin.fn_org_admin_trg_interface();
drop trigger if exists trg_org_admin_access_on_privilege on admin.privilege;
create trigger trg_org_admin_access_on_privilege after insert or update of status, privilege_code on admin.privilege
  for each row when (new.status) execute function admin.fn_org_admin_trg_privilege();
drop trigger if exists trg_org_admin_access_on_application on admin.application;
create trigger trg_org_admin_access_on_application after insert or update of default_admin_role_code, status on admin.application
  for each row when (new.status and new.default_admin_role_code is not null) execute function admin.fn_org_admin_trg_application();
drop trigger if exists trg_org_admin_access_on_role on admin.role;
create trigger trg_org_admin_access_on_role after insert or update of status, role_code, organization_id, application_id on admin.role
  for each row when (new.status and new.organization_id is null) execute function admin.fn_org_admin_trg_role();
drop trigger if exists trg_org_admin_access_on_org_application on admin.organization_application;
create trigger trg_org_admin_access_on_org_application after insert or update of status on admin.organization_application
  for each row when (new.status) execute function admin.fn_org_admin_trg_org_application();
drop trigger if exists trg_org_admin_access_on_user_role_ins on admin.user_role;
create trigger trg_org_admin_access_on_user_role_ins after insert on admin.user_role
  referencing new table as nt for each statement execute function admin.fn_org_admin_trg_user_role();
drop trigger if exists trg_org_admin_access_on_user_role_upd on admin.user_role;
create trigger trg_org_admin_access_on_user_role_upd after update on admin.user_role
  referencing new table as nt for each statement execute function admin.fn_org_admin_trg_user_role();
drop trigger if exists trg_org_admin_access_on_user_organization_ins on admin.user_organization;
create trigger trg_org_admin_access_on_user_organization_ins after insert on admin.user_organization
  referencing new table as nt for each statement execute function admin.fn_org_admin_trg_user_organization();
drop trigger if exists trg_org_admin_access_on_user_organization_upd on admin.user_organization;
create trigger trg_org_admin_access_on_user_organization_upd after update on admin.user_organization
  referencing new table as nt for each statement execute function admin.fn_org_admin_trg_user_organization();

-- every function above is internal: nobody (the database owner and the triggers still run them)
do $grants$
declare r record;
begin
  for r in select p.oid::regprocedure as sig from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'admin' and (p.proname like 'fn\_org\_admin\_%' or p.proname = 'fn_full_access_expansion_codes') loop
    execute format('revoke all on function %s from public, anon, authenticated', r.sig);
    if exists (select 1 from pg_roles where rolname = 'service_role') then execute format('revoke all on function %s from service_role', r.sig); end if;
  end loop;
end $grants$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- BACKFILL (hard errors here roll the whole file back)
-- ---------------------------------------------------------------------------------------------------------------------------------
do $backfill$
declare v jsonb;
begin
  v := admin.fn_org_admin_apply();
  raise notice 'backfill: %', v;
end $backfill$;

-- PAYROLL_ADMIN: assignable and enabled for every MFIN organization (it remains the role for payroll staff who are not admins).
do $payroll_admin$
declare v_id bigint; v_was boolean;
begin
  select role_id, org_assignable into v_id, v_was from admin.role where role_code = 'PAYROLL_ADMIN' and organization_id is null and status;
  if v_id is null then
    raise warning 'ORG_ADMIN_FULL_ACCESS: PAYROLL_ADMIN not found; org_assignable not changed.';
  else
    begin
      insert into app_audit.org_admin_access_log (kind, key, prev) select 'payroll_admin_org_role_before', jsonb_build_object('organization_id', organization_id, 'role_id', role_id), null
        from admin.organization_role where role_id = v_id;
      if v_was is distinct from true then
        insert into app_audit.org_admin_access_log (kind, key, prev) values ('payroll_admin_org_assignable', jsonb_build_object('role_id', v_id), jsonb_build_object('org_assignable', coalesce(v_was, false)));
      end if;
      update admin.role set org_assignable = true where role_id = v_id and org_assignable is distinct from true;
      perform admin.fn_sync_global_role_enablement(v_id);
      insert into app_audit.org_admin_access_log (kind, key, prev) select 'payroll_admin_org_role_added', jsonb_build_object('organization_id', o.organization_id, 'role_id', o.role_id), null
        from admin.organization_role o where o.role_id = v_id
          and not exists (select 1 from app_audit.org_admin_access_log l where l.kind = 'payroll_admin_org_role_before' and l.key = jsonb_build_object('organization_id', o.organization_id, 'role_id', o.role_id));
    exception when others then
      raise warning 'ORG_ADMIN_FULL_ACCESS: PAYROLL_ADMIN org_assignable step skipped (SQLSTATE %): %. Org admins already have payroll through MFIN_ADMIN.', sqlstate, sqlerrm;
    end;
  end if;
end $payroll_admin$;

-- ---------------------------------------------------------------------------------------------------------------------------------
-- POSTCHECK (the same invariants as the VERIFY file; any gap rolls the file back)
-- ---------------------------------------------------------------------------------------------------------------------------------
do $postcheck$
declare v_n bigint; v_exp text[];
begin
  select count(*) into v_n from admin.fn_org_admin_target_grants() t
   where not exists (select 1 from admin.role_interface_privilege x where x.role_id = t.role_id and x.interface_id = t.interface_id
                       and x.privilege_id = t.privilege_id and x.effect = 'ALLOW' and x.status);
  if v_n > 0 then raise exception 'ORG_ADMIN_ACCESS_POSTCHECK: % protected grant row(s) missing. Rolling back.', v_n; end if;

  select count(*) into v_n from admin.fn_org_admin_who() w
   join admin.fn_org_admin_covered_interfaces() ci on ci.role_id = w.role_id
   join admin.application_module am on am.module_id = ci.module_id and am.application_id = ci.application_id and am.status
   join admin.organization_application oa on oa.organization_id = w.organization_id and oa.application_id = ci.application_id and oa.status
   where admin.fn_is_valid_user_role_assignment(w.auth_user_id, w.role_id, w.organization_id, ci.application_id, ci.module_id, ci.interface_id)
     and not exists (select 1 from admin.user_role x where x.auth_user_id = w.auth_user_id and x.organization_id = w.organization_id
                       and x.role_id = w.role_id and x.interface_id = ci.interface_id and x.status);
  if v_n > 0 then raise exception 'ORG_ADMIN_ACCESS_POSTCHECK: % holder row(s) still missing. Rolling back.', v_n; end if;

  if (select count(*) from pg_trigger where tgname like 'trg\_org\_admin\_access\_on\_%' and not tgisinternal) <> 9 then
    raise exception 'ORG_ADMIN_ACCESS_POSTCHECK: expected 9 automation triggers. Rolling back.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'admin' and p.proname like 'fn\_org\_admin\_%'
             and (has_function_privilege('authenticated', p.oid, 'execute') or has_function_privilege('anon', p.oid, 'execute'))) then
    raise exception 'ORG_ADMIN_ACCESS_POSTCHECK: an internal function is client-callable. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261031100000', 'org_admin_full_access') on conflict (version) do nothing;

commit;

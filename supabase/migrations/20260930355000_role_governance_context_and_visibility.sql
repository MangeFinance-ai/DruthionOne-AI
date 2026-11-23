-- Druthion One -- role governance context model: provider-root management vs. tenant inspection
-- vs. an ordinary Organization Administrator, and the ONE shared, server-authoritative role
-- directory that replaces ad-hoc client-side filtering.
--
-- ⚠️ NOT APPLIED. Written, reviewed and tested locally only. Depends on 20260930353000 (role_code
--    uniqueness) and 20260930354000 (organization_role enable/disable) -- both preserved unchanged.
--
-- ============================================================================================
-- ROOT CAUSE 1 -- WHY GLOBAL ROLES "DISAPPEAR" AT PROVIDER ROOT
-- ============================================================================================
-- Traced the whole path: RoleListPage.tsx -> role.service.ts's getRoles(organizationId,
-- applicationId) -> a plain `select * from role` filtered client-side by
-- `.or('organization_id.is.null,organization_id.eq.<org>')` AND `.eq('application_id',
-- <activeApplicationId>)` -> RLS (role_select / admin.fn_can_view_role_row). RLS was never the
-- problem: fn_can_view_role_row's first arm is `admin.fn_is_confirmed_administrator()`, which is
-- unconditionally true for a confirmed System Administrator regardless of scope -- every role row
-- is readable. The actual filtering that hides rows happens in the CLIENT CALL: RoleListPage
-- passes `activeApplicationId` (which product is currently switched to in the top nav) into
-- getRoles, which filters `application_id = activeApplicationId`. A role's OWN application_id
-- describes what PRODUCT it governs -- an entirely different axis from "which product is
-- currently active in the nav" -- so switching the nav to MFIN hides every WFO role, switching to
-- WFO hides every MFIN role, and neither axis has anything to do with organization scope at all.
-- This is exactly what this task's own table requires NOT happen: "System Administrator at
-- provider root: ALL global roles from EVERY application."
--
-- THE FIX IS NOT A CLIENT FILTER CHANGE -- it is admin.fn_role_directory(), a new
-- zero-argument, server-authoritative function (same shape as wfo.fn_employee_directory /
-- admin.fn_administration_employee_directory): active organization is resolved from
-- admin.user_context server-side, never from a parameter, and the whole visibility table this
-- task specifies is implemented in ONE place.
--
-- ============================================================================================
-- ROOT CAUSE 2 -- WHY ROLE PERMISSIONS SHOWED AN ORGANIZATION DROPDOWN FOR A GLOBAL ROLE
-- ============================================================================================
-- role_interface_privilege carries NO organization_id column -- a role's permissions are one set,
-- period (RoleForm.tsx's own long-standing comment says this explicitly). ApplicationGrantMatrix's
-- "Organization" control was never a scope selector for the GRANT (nothing about it was ever sent
-- to fn_save_role_grants) -- it only filtered the "assigned users" PREVIEW panel, populated from
-- getOrganizationsForRole(roleId): every organization where ANYONE currently holds that role. For
-- a global role like MFIN_ADMIN, held today in more than one tenant, that produced a dropdown that
-- LOOKS like "pick which organization's copy of this role you're editing" when no such thing
-- exists -- editing the grants edits the ONE role, everywhere it is held, unconditionally. This
-- migration's counterpart frontend fix (ApplicationGrantMatrix.tsx) replaces that dropdown with
-- fixed read-only text derived from role.organization_id alone: "All organizations" for a global
-- role, the owning organization's name for an organization-owned one -- never a picker, never a
-- computed/joined value the browser could substitute.
--
-- ============================================================================================
-- THE CONTEXT MODEL -- ONE NEW PREDICATE, REUSING 20260930200000's OWN PATTERN
-- ============================================================================================
-- 20260930200000_root_tenant_read_only_and_org_onboarding.sql already established the exact
-- principle this task asks for -- "ROOT gets full write authority ONLY in its own home
-- organization; READ everywhere else it can enter" -- for organization membership and access
-- assignment. It deliberately left admin.fn_can_create_role / fn_can_manage_role /
-- fn_can_manage_role_interface_privilege's GLOBAL-role branch as a plain
-- admin.fn_is_confirmed_administrator() check, because at the time a global role's scope wasn't
-- being asked to depend on the caller's CURRENT organization at all. This task now asks for
-- exactly that: a confirmed System Administrator switched into a tenant must see global role
-- definitions read-only, the same as everything else 200000 already restricts there. The fix is
-- the SAME PATTERN CONTINUED, not a new one: admin.fn_is_confirmed_administrator_at_provider_root()
-- (confirmed administrator AND admin.fn_caller_organization_id() = admin.fn_provider_organization_id())
-- replaces the plain confirmed-administrator check in exactly the GLOBAL branch of those three
-- functions. The organization-scoped branch of all three -- already correctly restrictive since
-- 200000 -- is byte-for-byte unchanged.
--
-- Reversible: supabase/rollbacks/20260930355000_role_governance_context_and_visibility_rollback.sql

begin;

-- ============================================================================================
-- PART 0 -- pre-image capture (three live functions this migration replaces), by oid
-- ============================================================================================
create temporary table _p355_pre on commit drop as
select p.oid as fn_oid, p.oid::regprocedure::text as signature, md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p
where p.oid in (
  to_regprocedure('admin.fn_can_create_role(bigint,bigint)'),
  to_regprocedure('admin.fn_can_manage_role(bigint,text)'),
  to_regprocedure('admin.fn_can_manage_role_interface_privilege(bigint,text)')
);

do $preflight$
begin
  if (select count(*) from _p355_pre) <> 3 then
    raise exception '20260930355000 requires fn_can_create_role/fn_can_manage_role/fn_can_manage_role_interface_privilege to already exist with their exact signatures. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_indexes where schemaname = 'admin' and tablename = 'role' and indexname = 'role_code_normalized_unique') then
    raise exception '20260930355000 requires 20260930353000 (role_code_normalized_unique) to have run first. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_enable_role_for_organization(bigint,bigint)') is null then
    raise exception '20260930355000 requires 20260930354000 (admin.fn_enable_role_for_organization) to have run first. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_is_confirmed_administrator()') is null
     or to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception '20260930355000 requires pre-existing platform predicates. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'application' and column_name = 'default_admin_role_code') then
    raise exception '20260930355000 requires admin.application.default_admin_role_code. Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================================
-- PART 1 -- admin.role.is_platform_protected. A DISPLAY/REPORTING flag only: the actual
-- retirement-blocking decision (20260930356000) re-derives protection live from the hardcoded
-- code list AND the default-admin-role match AND this flag (belt and suspenders) -- never trusts
-- a single mutable column alone for something this consequential.
-- ============================================================================================
alter table admin.role add column if not exists is_platform_protected boolean not null default false;

comment on column admin.role.is_platform_protected is
  '20260930355000: true for a role a human has explicitly marked platform-protected, in addition to the always-checked hardcoded list and application.default_admin_role_code match in admin.fn_is_platform_protected_role. Informational/reporting -- retirement re-derives protection independently.';

-- ⚠️ CONFIRMED LIVE: admin.role carries trg_protect_role_scope (fn_protect_role_scope, BEFORE
--    UPDATE), which refuses any UPDATE to a global role (OLD.organization_id IS NULL) unless
--    admin.fn_is_confirmed_administrator() is true -- and that resolves through auth.uid(), which
--    is NULL for a migration running outside a PostgREST/Auth request. That guard is correct for
--    every ordinary caller and is NOT weakened here: it is disabled for the width of this ONE
--    backfill UPDATE only, inside this same transaction, and re-enabled immediately after. If
--    anything below raises before it is re-enabled, the whole transaction (and the DISABLE with
--    it) rolls back -- the trigger can never be left off.
alter table admin.role disable trigger trg_protect_role_scope;

update admin.role
set is_platform_protected = true
where role_code in ('ADMIN', 'ORG_ADMIN', 'WFO_ADMIN', 'MFIN_ADMIN', 'PLATFORM_ADMINISTRATOR', 'DTS_CORE_ADMIN', 'DRUTHIAI_ADMIN')
  and is_platform_protected = false;

alter table admin.role enable trigger trg_protect_role_scope;

-- ============================================================================================
-- PART 2 -- the canonical protected-role predicate. Single source of truth for "may this role
-- ever be retired or deleted" -- used by 20260930356000 and exposed to the directory for display.
-- ============================================================================================
create or replace function admin.fn_is_platform_protected_role(p_role_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and (
        r.is_platform_protected
        or r.role_code in ('ADMIN', 'ORG_ADMIN', 'WFO_ADMIN', 'MFIN_ADMIN', 'PLATFORM_ADMINISTRATOR', 'DTS_CORE_ADMIN', 'DRUTHIAI_ADMIN')
        or exists (select 1 from admin.application a where a.default_admin_role_code = r.role_code)
      )
  );
$function$;

comment on function admin.fn_is_platform_protected_role(bigint) is
  '20260930355000: the ONE place "is this role protected from retirement/deletion" is decided. True for the explicit flag, the hardcoded platform-role-code list, or any application''s own default_admin_role_code -- checked together so a single wrong flag can never under-protect a role.';

revoke all on function admin.fn_is_platform_protected_role(bigint) from public;
grant execute on function admin.fn_is_platform_protected_role(bigint) to authenticated;

-- ============================================================================================
-- PART 3 -- the root-context predicate. Reuses 20260930200000's own principle: full write
-- authority only in ROOT's own home organization, read-only (or, elsewhere, whatever the
-- caller's OWN real grants say) anywhere else it can enter.
-- ============================================================================================
create or replace function admin.fn_is_confirmed_administrator_at_provider_root()
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select admin.fn_is_confirmed_administrator()
    and admin.fn_caller_organization_id() = admin.fn_provider_organization_id();
$function$;

comment on function admin.fn_is_confirmed_administrator_at_provider_root() is
  '20260930355000: true only for a confirmed System Administrator whose CURRENT active organization (admin.fn_caller_organization_id, i.e. Switch Entity''s server-side state) is the platform provider itself. False the instant that same identity switches into any tenant -- continues 20260930200000''s "full write authority only in ROOT''s own home organization" principle into global role management, which 200000 deliberately left unrestricted because global-role scope did not yet depend on the caller''s active organization.';

revoke all on function admin.fn_is_confirmed_administrator_at_provider_root() from public;
grant execute on function admin.fn_is_confirmed_administrator_at_provider_root() to authenticated;

-- ============================================================================================
-- PART 4 -- fn_can_create_role: GLOBAL branch only. Organization-scoped branch byte-identical.
-- ============================================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_can_create_role"("p_organization_id" bigint, "p_application_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    case
      -- ⚠️ 20260930355000: root-context, not merely confirmed-administrator-anywhere. See
      -- admin.fn_is_confirmed_administrator_at_provider_root's comment for why.
      when p_organization_id is null then admin.fn_is_confirmed_administrator_at_provider_root()
      else
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ROLES'], 'CREATE')
        and exists (select 1 from admin.application a where a.application_id = p_application_id and a.status = true)
        and exists (select 1 from admin.organization_application oa where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true)
    end;
$$;

comment on function admin.fn_can_create_role(bigint, bigint) is
  '20260930355000: global-role branch now requires provider-root context (admin.fn_is_confirmed_administrator_at_provider_root), not merely a confirmed administrator anywhere. Organization-scoped branch unchanged since 20260930200000.';

-- ============================================================================================
-- PART 5 -- fn_can_manage_role: GLOBAL branch only. Organization-scoped branch byte-identical.
-- ============================================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_role"("p_role_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator_at_provider_root())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLES'], upper(p_privilege_code))
        )
      )
  );
$$;

comment on function admin.fn_can_manage_role(bigint, text) is
  '20260930355000: global-role branch now requires provider-root context. Organization-scoped branch unchanged since 20260930200000.';

-- ============================================================================================
-- PART 6 -- fn_can_manage_role_interface_privilege: GLOBAL branch only.
-- ============================================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_role_interface_privilege"("p_role_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and r.status = true
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator_at_provider_root())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], upper(p_privilege_code))
        )
      )
  );
$$;

comment on function admin.fn_can_manage_role_interface_privilege(bigint, text) is
  '20260930355000: global-role branch now requires provider-root context. Organization-scoped branch unchanged since 20260930200000.';

-- ============================================================================================
-- PART 7 -- admin.fn_role_directory(): the ONE shared, server-authoritative role list.
-- ============================================================================================
create or replace function admin.fn_role_directory()
returns table (
  role_id bigint,
  role_code text,
  role_name text,
  role_description text,
  organization_id bigint,
  organization_name text,
  application_id bigint,
  application_name text,
  status boolean,
  scope text,
  is_protected boolean,
  can_edit boolean,
  is_root_context boolean
)
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_active_org bigint;
  v_provider bigint;
  v_is_admin boolean;
  v_is_root boolean;
begin
  if v_caller is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  v_active_org := admin.fn_caller_organization_id();
  if v_active_org is null then
    return;
  end if;

  v_provider := admin.fn_provider_organization_id();
  v_is_admin := admin.fn_is_confirmed_administrator();
  v_is_root := v_is_admin and v_active_org = v_provider;

  -- ⚠️ ORDINARY EMPLOYEE: NO ROLES ACCESS. Not a client-side hide -- an empty result even for a
  -- direct RPC call. Confirmed administrators bypass this (they can always at least READ).
  if not v_is_admin and not admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'READ') then
    return;
  end if;

  return query
  select
    r.role_id,
    r.role_code::text,
    r.role_name::text,
    r.role_description::text,
    r.organization_id,
    o.organization_name::text,
    r.application_id,
    a.application_name::text,
    r.status,
    case when r.organization_id is null then 'global' else 'organization' end,
    admin.fn_is_platform_protected_role(r.role_id),
    -- ⚠️ EDIT AUTHORITY, NOT VISIBILITY. A global role is editable ONLY at provider root -- a
    -- confirmed administrator switched into a tenant, or an ordinary Organization Administrator,
    -- both see it read-only (this task's table, "Global role definitions are also read-only
    -- outside provider-root management context"). An organization-owned role is editable ONLY by
    -- an ordinary (non-confirmed-administrator) caller with ROLES/UPDATE in ITS OWN organization
    -- -- a confirmed administrator merely switched into that same tenant still sees it read-only
    -- (20260930200000's "a Root switched into a tenant is read-only there", continued here).
    case
      when r.organization_id is null then v_is_root
      else (not v_is_admin) and r.organization_id = v_active_org and admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'UPDATE')
    end,
    v_is_root
  from admin.role r
  join admin.application a on a.application_id = r.application_id and a.status = true
  left join admin.organization o on o.organization_id = r.organization_id
  where r.status = true
    and (
      -- ROOT CONTEXT: every global role from every application, plus the provider's own local
      -- roles (never gated on organization_role enablement, per this task's explicit rule).
      (v_is_root and (r.organization_id is null or r.organization_id = v_provider))
      or
      -- EVERYONE ELSE (a confirmed administrator switched into a tenant, an ordinary Organization
      -- Administrator, or any other identity with ROLES READ): that organization's own roles,
      -- plus a global role only when it is active, its application is provisioned to this
      -- organization, and it is EXPLICITLY ENABLED there (admin.organization_role) -- never the
      -- literal ADMIN role, which is never tenant-eligible under any condition.
      (not v_is_root and (
        r.organization_id = v_active_org
        or (
          r.organization_id is null
          and r.role_code <> 'ADMIN'
          and admin.fn_effective_organization_application(v_active_org, r.application_id)
          and exists (
            select 1 from admin.organization_role oro
            where oro.role_id = r.role_id and oro.organization_id = v_active_org and oro.status = true
          )
        )
      ))
    )
  order by (r.organization_id is not null), r.role_name;
end;
$function$;

comment on function admin.fn_role_directory() is
  '20260930355000: the ONE role list. Active organization is resolved server-side from admin.user_context, never from a parameter. Root context (confirmed administrator at the provider organization) sees every global role from every application, never gated on organization_role enablement. Everywhere else -- a confirmed administrator switched into a tenant, an ordinary Organization Administrator, or any other identity -- sees that organization''s own roles plus global roles explicitly enabled for it. can_edit reflects write authority, computed per row, so the frontend never re-derives read-only-ness itself.';

revoke all on function admin.fn_role_directory() from public, anon, service_role;
grant execute on function admin.fn_role_directory() to authenticated;

-- ============================================================================================
-- PART 8 -- postconditions
-- ============================================================================================
do $postcheck$
declare
  v_oid oid;
  v_pre_oid oid;
  v_src text;
begin
  -- fn_can_create_role
  v_oid := to_regprocedure('admin.fn_can_create_role(bigint,bigint)');
  select fn_oid into v_pre_oid from _p355_pre where signature = 'admin.fn_can_create_role(bigint,bigint)';
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: fn_can_create_role oid missing or changed. Rolling back.';
  end if;
  select prosrc into v_src from pg_proc where oid = v_oid;
  if v_src not like '%fn_is_confirmed_administrator_at_provider_root()%' then
    raise exception 'Postcondition failed: fn_can_create_role''s global branch was not hardened. Rolling back.';
  end if;
  if v_src not like '%fn_has_interface_privilege_in_org(p_organization_id, array[''ROLES''], ''CREATE'')%' then
    raise exception 'Postcondition failed: fn_can_create_role''s organization-scoped branch was altered. Rolling back.';
  end if;

  -- fn_can_manage_role
  v_oid := to_regprocedure('admin.fn_can_manage_role(bigint,text)');
  select fn_oid into v_pre_oid from _p355_pre where signature = 'admin.fn_can_manage_role(bigint,text)';
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: fn_can_manage_role oid missing or changed. Rolling back.';
  end if;
  select prosrc into v_src from pg_proc where oid = v_oid;
  if v_src not like '%fn_is_confirmed_administrator_at_provider_root()%' then
    raise exception 'Postcondition failed: fn_can_manage_role''s global branch was not hardened. Rolling back.';
  end if;

  -- fn_can_manage_role_interface_privilege
  v_oid := to_regprocedure('admin.fn_can_manage_role_interface_privilege(bigint,text)');
  select fn_oid into v_pre_oid from _p355_pre where signature = 'admin.fn_can_manage_role_interface_privilege(bigint,text)';
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: fn_can_manage_role_interface_privilege oid missing or changed. Rolling back.';
  end if;
  select prosrc into v_src from pg_proc where oid = v_oid;
  if v_src not like '%fn_is_confirmed_administrator_at_provider_root()%' then
    raise exception 'Postcondition failed: fn_can_manage_role_interface_privilege''s global branch was not hardened. Rolling back.';
  end if;

  -- fn_role_directory
  if to_regprocedure('admin.fn_role_directory()') is null then
    raise exception 'Postcondition failed: admin.fn_role_directory() does not exist.';
  end if;
  v_src := pg_get_functiondef('admin.fn_role_directory()'::regprocedure);
  if v_src not like '%v_active_org = v_provider%' then
    raise exception 'Postcondition failed: root-context detection is missing from fn_role_directory.';
  end if;
  if v_src not like '%organization_role oro%' then
    raise exception 'Postcondition failed: tenant enablement check is missing from fn_role_directory.';
  end if;
  if v_src like '%p_organization_id%' or v_src like '%p_application_id%' then
    raise exception 'Postcondition failed: fn_role_directory unexpectedly accepts a scope parameter -- it must be server-resolved only.';
  end if;
  if has_function_privilege('anon', 'admin.fn_role_directory()', 'EXECUTE') or has_function_privilege('service_role', 'admin.fn_role_directory()', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute fn_role_directory.';
  end if;

  if to_regprocedure('admin.fn_is_platform_protected_role(bigint)') is null
     or to_regprocedure('admin.fn_is_confirmed_administrator_at_provider_root()') is null then
    raise exception 'Postcondition failed: a required new predicate is missing.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'is_platform_protected') then
    raise exception 'Postcondition failed: admin.role.is_platform_protected column is missing.';
  end if;
  if exists (select 1 from admin.role where role_code = 'ADMIN' and not is_platform_protected) then
    raise exception 'Postcondition failed: ADMIN was not backfilled as platform-protected.';
  end if;

  raise notice 'Postconditions passed. Global-role management now requires provider-root context; admin.fn_role_directory() is the single shared role visibility source.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';

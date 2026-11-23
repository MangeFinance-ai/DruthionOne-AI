-- ⚠️ SUPERSEDED (2026-10-07): do NOT apply. The Employees directory is re-implemented, UUID-native and with an explicit platform-wide argument, in 20261007200000_employee_directories.sql.
-- Druthion One -- one server-authoritative WFO employee directory: existing single-organization
-- behavior for a tenant, root-administrator aggregation ONLY when the platform-provider
-- organization is active AND the caller is a confirmed System Administrator.
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
-- The WFO Employees screen (EmployeeListPage.tsx / wfo-employee.service.ts's selectEmployees)
-- reads wfo.wfo_employee directly, filtered to exactly one organization_id -- correct and
-- unchanged for an ordinary tenant. There was no way to see, from Druthion Platform Operations,
-- which descendant organizations' people are their Organization Administrator, without either
-- widening that one-organization filter (which would let an ordinary tenant see siblings too) or
-- issuing multiple unrestricted browser queries across organizations (which no RLS policy on
-- wfo.wfo_employee bounds to "administrators only" -- it bounds to "organizations the caller
-- holds WFO_HR_EMPLOYEE READ in", nothing about role).
--
-- ⚠️ ONE FUNCTION, NOT TWO CODE PATHS THE BROWSER CHOOSES BETWEEN. The caller never says "give me
--    the root view" or "give me organization N" -- both the active organization and the active
--    application are resolved from admin.user_context, server-side, exactly once. A tenant
--    administrator cannot request another organization's rows because there is no parameter that
--    names one; a request for the platform-provider organization's OWN view only ever returns
--    that server-resolved organization's aggregation.
--
-- ⚠️ CORRECTED: WFO_HR_EMPLOYEE READ ALONE DOES NOT AUTHORIZE ROOT AGGREGATION. An earlier draft
--    of this function treated the shared WFO_HR_EMPLOYEE READ check (reproducing
--    wfo_employee_resources_select, since SECURITY DEFINER bypasses RLS) as sufficient gating for
--    BOTH branches. It is not: that privilege is exactly what an ORDINARY employee of the provider
--    organization holds too (an HR/People-ops person, say, with no administrative role at all) --
--    it says nothing about whether the caller is a System Administrator, so it cannot be what
--    decides whether the aggregation branch runs. The root branch now ALSO requires
--    admin.fn_user_holds_admin_role(auth.uid()) -- the same confirmed-System-Administrator
--    predicate fn_can_create_organization, fn_assign_access and fn_is_confirmed_administrator
--    already anchor on -- checked in ADDITION to, never instead of, the WFO_HR_EMPLOYEE READ gate.
--    Root authority is NEVER inferred merely from the active organization being the provider, and
--    NEVER from holding an ordinary interface privilege there. An ordinary provider employee who
--    is not a confirmed administrator falls through to the TENANT branch instead -- they see
--    Druthion Platform Operations' own local employees, exactly like any other organization's
--    member sees their own, never the cross-tenant aggregation.
--
-- ⚠️ ROOT AGGREGATION IS BOUNDED BY THE ACTIVE APPLICATION, NOT JUST THE HIERARCHY. A descendant
--    organization's administrator appears only when that organization is itself effectively
--    entitled to the caller's active application (admin.fn_effective_organization_application,
--    the EXISTING ancestor-aware entitlement oracle -- reused, not re-derived). Losing WFO
--    entitlement removes that organization's administrator from this view on the very next call;
--    nothing is cached or denormalized.
--
-- ⚠️ THE ROLE QUALIFICATION IS THE GLOBAL SEEDED TEMPLATE, ACTIVE, IN THE EMPLOYEE'S OWN
--    ORGANIZATION -- FOUR CONDITIONS, NOT ONE. `r.role_code in ('ADMIN','ORG_ADMIN')` alone would
--    let an INACTIVE role grant, or an ORGANIZATION-OWNED custom role that happens to reuse one of
--    those two code strings (role.organization_id IS NOT NULL -- a tenant's own role, never the
--    seeded template), qualify an employee who should not appear here at all. All four are
--    required together: the grant (`ur.status = true`) and the role definition
--    (`r.status = true`) must both be active, the role must be the GLOBAL template
--    (`r.organization_id IS NULL`) and not a same-named organization-owned one, and it must be
--    ASSIGNED in the employee's own organization (`ur.organization_id = e.organization_id`).
--
-- ⚠️ EXISTS, NOT A JOIN, FOR THE ROLE QUALIFICATION. admin.user_role is one row PER INTERFACE a
--    role covers (see rbac-role-provisioning-model), so a plain join against it would return one
--    result row per interface grant, not one per employee. An EXISTS collapses that back to
--    "holds ADMIN or ORG_ADMIN in their own organization at all", regardless of how many
--    interface-level rows -- or, live today, how many DUPLICATE interface-level rows (see
--    20260930351000) -- that grant is materialized as.
--
-- ⚠️ EMPLOYEE OWNERSHIP NEVER CHANGES. This reads wfo.wfo_employee.organization_id as-is and
--    returns it alongside a resolved organization_name for display -- it does not write anything,
--    copy anyone, or create a second row. An employee belongs to exactly the organization their
--    own row says, root view or not.
--
-- Reversible: supabase/rollbacks/20260930352000_wfo_employee_directory_root_aggregation_rollback.sql

begin;

do $preflight$
begin
  if to_regclass('wfo.wfo_employee') is null then
    raise exception '20260930352000 requires wfo.wfo_employee. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='wfo' and table_name='wfo_employee' and column_name='auth_user_id') then
    raise exception '20260930352000 requires wfo.wfo_employee.auth_user_id (auth-uuid identity core). Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='admin' and table_name='user_context' and column_name='active_application_id') then
    raise exception '20260930352000 requires admin.user_context.active_application_id. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception '20260930352000 requires admin.fn_provider_organization_id(). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then
    raise exception '20260930352000 requires admin.fn_effective_organization_application(bigint,bigint). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception '20260930352000 requires admin.fn_has_interface_privilege_in_org(bigint,text[],text). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_user_holds_admin_role(uuid)') is null then
    raise exception '20260930352000 requires admin.fn_user_holds_admin_role(uuid) -- the confirmed-System-Administrator predicate the root branch is gated on. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception '20260930352000 requires admin.fn_session_must_change_password(). Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role where role_code = 'ADMIN' and organization_id is null)
     or not exists (select 1 from admin.role where role_code = 'ORG_ADMIN' and organization_id is null) then
    raise exception '20260930352000 requires the global ADMIN and ORG_ADMIN role templates. Nothing was changed.';
  end if;
end $preflight$;

create or replace function wfo.fn_employee_directory()
returns table (
  employee_id uuid,
  organization_id bigint,
  organization_name text,
  employee_number text,
  first_name text,
  middle_name text,
  last_name text,
  preferred_name text,
  work_email text,
  work_phone text,
  title text,
  department_id uuid,
  job_id uuid,
  manager_employee_id uuid,
  employment_type text,
  employment_status text,
  hire_date date,
  work_location_id uuid,
  work_location text,
  auth_user_id uuid,
  profile_image_path text,
  profile_image_updated_at timestamptz,
  created_at timestamptz,
  updated_at timestamptz
)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_active_org bigint;
  v_active_app bigint;
  v_provider bigint;
begin
  if v_caller is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  -- Both the active organization and the active application are resolved from the caller's OWN
  -- server-side session context -- there is no parameter for either, so no crafted input can
  -- widen scope or substitute a different organization/application.
  select uc.active_organization_id, uc.active_application_id
    into v_active_org, v_active_app
  from admin.user_context uc
  where uc.auth_user_id = v_caller;

  if v_active_org is null then
    return;
  end if;

  -- ⚠️ REQUIRED FOR BOTH BRANCHES, BUT NOT SUFFICIENT FOR ROOT ON ITS OWN. See migration header --
  -- this is the SAME predicate wfo.wfo_employee's own RLS policy (wfo_employee_resources_select)
  -- uses, reproduced explicitly because SECURITY DEFINER bypasses RLS. It answers "can this caller
  -- see WFO employees in their own active organization at all" -- an ordinary employee of the
  -- provider organization satisfies this just as validly as a System Administrator does, which is
  -- exactly why root authority is decided by a SEPARATE check below, never by this one.
  if not admin.fn_has_interface_privilege_in_org(v_active_org, array['WFO_HR_EMPLOYEE']::text[], 'READ') then
    raise exception 'You do not have permission to view employees in the active organization.' using errcode = '42501';
  end if;

  v_provider := admin.fn_provider_organization_id();

  -- ⚠️ ROOT AUTHORITY: the active organization being the provider is necessary but never
  -- sufficient. admin.fn_user_holds_admin_role(v_caller) is the same confirmed-System-Administrator
  -- predicate the rest of the platform anchors on (fn_is_confirmed_administrator,
  -- fn_can_create_organization, fn_assign_access's own ADMIN-role branch) -- never re-derived,
  -- never inferred from the active organization or from any interface privilege. An ordinary
  -- provider employee who is not a confirmed administrator falls through to the TENANT branch.
  if v_provider is not null and v_active_org = v_provider and admin.fn_user_holds_admin_role(v_caller) then
    -- ═══ ROOT: the global System Administrator plus every descendant organization's
    -- ADMIN/ORG_ADMIN employee, bounded by entitlement to the active application. ═══
    if v_active_app is null then
      return;
    end if;

    return query
    with recursive subtree as (
      select o.organization_id, array[o.organization_id]::bigint[] as visited, 0 as depth
      from admin.organization o
      where o.organization_id = v_active_org and o.status = true
      union all
      select child.organization_id, st.visited || child.organization_id, st.depth + 1
      from subtree st
      join admin.organization child on child.parent_organization_id = st.organization_id
      where child.status = true and not child.organization_id = any(st.visited) and st.depth < 64
    )
    select
      e.employee_id, e.organization_id, o.organization_name::text, e.employee_number,
      e.first_name::text, e.middle_name::text, e.last_name::text, e.preferred_name::text,
      e.work_email::text, e.work_phone::text, e.title::text, e.department_id, e.job_id,
      e.manager_employee_id, e.employment_type::text, e.employment_status::text, e.hire_date,
      e.work_location_id, e.work_location::text, e.auth_user_id,
      e.profile_image_path::text, e.profile_image_updated_at, e.created_at, e.updated_at
    from wfo.wfo_employee e
    join subtree s on s.organization_id = e.organization_id
    join admin.organization o on o.organization_id = e.organization_id
    where e.auth_user_id is not null
      and admin.fn_effective_organization_application(e.organization_id, v_active_app)
      -- ⚠️ HARDENED ROLE QUALIFICATION -- see migration header. All four required together:
      -- an ACTIVE grant, of an ACTIVE, GLOBAL SEEDED role template (never an organization-owned
      -- role of the same code), assigned in the employee's OWN organization.
      and exists (
        select 1
        from admin.user_role ur
        join admin.role r on r.role_id = ur.role_id
        where ur.auth_user_id = e.auth_user_id
          and ur.organization_id = e.organization_id
          and ur.status = true
          and r.status = true
          and r.organization_id is null
          and r.role_code in ('ADMIN', 'ORG_ADMIN')
      )
    order by e.created_at desc, e.employee_id;
  else
    -- ═══ TENANT (also covers an ordinary provider-organization employee, or a caller not a
    -- confirmed System Administrator, even when the provider is their active organization):
    -- existing single-organization behavior, unchanged in substance. ═══
    return query
    select
      e.employee_id, e.organization_id, o.organization_name::text, e.employee_number,
      e.first_name::text, e.middle_name::text, e.last_name::text, e.preferred_name::text,
      e.work_email::text, e.work_phone::text, e.title::text, e.department_id, e.job_id,
      e.manager_employee_id, e.employment_type::text, e.employment_status::text, e.hire_date,
      e.work_location_id, e.work_location::text, e.auth_user_id,
      e.profile_image_path::text, e.profile_image_updated_at, e.created_at, e.updated_at
    from wfo.wfo_employee e
    join admin.organization o on o.organization_id = e.organization_id
    where e.organization_id = v_active_org
    order by e.first_name;
  end if;
end;
$function$;

comment on function wfo.fn_employee_directory() is
  'The ONE WFO employee directory read. Active organization and application are resolved server-side from admin.user_context, never from a parameter. Root aggregation (every descendant''s ADMIN/ORG_ADMIN employee entitled to the active application) runs ONLY when the active organization is the platform provider AND the caller is a confirmed System Administrator (admin.fn_user_holds_admin_role) -- WFO_HR_EMPLOYEE READ there is necessary but never sufficient. Anywhere else (including an ordinary provider employee), returns exactly that organization''s own employees, unchanged from the prior direct-table behavior. See migration 20260930352000.';

revoke all on function wfo.fn_employee_directory() from public, anon, service_role;
grant execute on function wfo.fn_employee_directory() to authenticated;

do $postcheck$
declare
  v_src text;
begin
  if to_regprocedure('wfo.fn_employee_directory()') is null then
    raise exception '20260930352000 post-condition failed: wfo.fn_employee_directory() does not exist. Rolling back.';
  end if;
  v_src := pg_get_functiondef('wfo.fn_employee_directory()'::regprocedure);

  if v_src not like '%admin.fn_effective_organization_application(%' then
    raise exception '20260930352000 post-condition failed: root aggregation does not use the effective entitlement oracle.';
  end if;
  if v_src not like '%admin.fn_user_holds_admin_role(v_caller)%' then
    raise exception '20260930352000 post-condition failed: root aggregation is not gated on confirmed-System-Administrator status.';
  end if;
  if v_src not like '%v_active_org = v_provider and admin.fn_user_holds_admin_role(v_caller)%' then
    raise exception '20260930352000 post-condition failed: the root branch condition does not require BOTH the provider organization AND confirmed-administrator status together.';
  end if;
  if v_src not like '%r.role_code in (''ADMIN'', ''ORG_ADMIN'')%' then
    raise exception '20260930352000 post-condition failed: the ADMIN/ORG_ADMIN role qualification is missing.';
  end if;
  if v_src not like '%r.status = true%' or v_src not like '%r.organization_id is null%' then
    raise exception '20260930352000 post-condition failed: the role qualification does not require an active, global (non-organization-owned) role template.';
  end if;
  if v_src not like '%ur.auth_user_id = e.auth_user_id%' then
    raise exception '20260930352000 post-condition failed: role qualification is not joined through auth_user_id.';
  end if;
  if v_src like '%ur.employee_id%' then
    raise exception '20260930352000 post-condition failed: employee_id must never be used as an authorization key.';
  end if;
  if v_src not like '%active_organization_id, uc.active_application_id%' then
    raise exception '20260930352000 post-condition failed: active organization/application are not resolved from admin.user_context.';
  end if;
  if v_src like '%p_organization_id%' or v_src like '%p_application_id%' then
    raise exception '20260930352000 post-condition failed: the function unexpectedly accepts an organization/application parameter -- scope must be derived server-side only.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_employee_directory()', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_employee_directory()', 'EXECUTE') then
    raise exception '20260930352000 post-condition failed: an unintended role can execute the directory.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_employee_directory()', 'EXECUTE') then
    raise exception '20260930352000 post-condition failed: authenticated cannot execute the directory.';
  end if;
end $postcheck$;

commit;

notify pgrst, 'reload schema';

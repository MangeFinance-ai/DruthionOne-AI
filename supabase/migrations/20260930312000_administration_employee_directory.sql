-- Administration's people directory now reads canonical wfo.wfo_employee rows.
-- admin.app_user is joined only as a temporary login-management bridge so an existing employee
-- can still open Manage Access / Set Password while those controls use the numeric profile id.
-- Scope is derived server-side from the active organization and authorized hierarchy; callers
-- cannot submit organization ids to widen it.
--
-- ⚠️ ROLE FILTER ADDED. This is a GOVERNANCE directory, not a headcount list: it must show the
--    global System Administrator plus Organization Administrators, never an ordinary employee or
--    a CEO who happens to be in scope, unless that person is explicitly assigned ORG_ADMIN.
--    Without this, the directory returned EVERY employee in the authorized subtree regardless of
--    role -- confirmed against the live definition of this exact function before this fix (no
--    predicate anywhere referenced admin.user_role or admin.role). The filter joins identity to
--    role through auth_user_id (never employee_id, never the legacy app_user_id bridge), and
--    requires the qualifying grant to be IN THE EMPLOYEE'S OWN ORGANIZATION -- which is exactly
--    where a global ADMIN anchor's user_role row lives for a System Administrator who is also an
--    employee of the platform-provider organization (its organization_id is the provider org,
--    the same org their wfo.wfo_employee row belongs to), and exactly where an Organization
--    Administrator's ORG_ADMIN grant lives for their own tenant. A System Administrator viewing
--    from the provider org sees both categories automatically, because fn_authorized_organizations()
--    already returns every organization for a confirmed administrator (unchanged by this fix) --
--    this migration only narrows WHICH EMPLOYEES within that already-authorized scope qualify.
--
-- ⚠️ APPLICATION-ENTITLEMENT FILTER ADDED. An administrator's OWN organization must be effectively
--    entitled to the caller's ACTIVE application (admin.fn_effective_organization_application --
--    the existing ancestor-aware entitlement oracle, reused rather than re-derived) before that
--    administrator appears at all. Without this, an Organization Administrator of a tenant that
--    was never provisioned the application currently open in Administration would still show up
--    in this application-scoped directory. The active application is resolved from
--    admin.user_context server-side, the same way the active organization already is -- never
--    trusted from a parameter, because there is no parameter for it.
--
-- ⚠️ ROLE QUALIFICATION HARDENED. `r.role_code in ('ADMIN','ORG_ADMIN')` alone would let an
--    INACTIVE role grant (ur.status = false, never revoked from the returned set) or an
--    ORGANIZATION-OWNED custom role that happens to reuse one of those two code strings
--    (r.organization_id IS NOT NULL -- a tenant's own role, never the seeded template) qualify an
--    employee who should not appear. Both r.status = true and r.organization_id IS NULL are now
--    required alongside ur.status = true, so only an active grant of the ACTIVE, GLOBAL SEEDED
--    template -- assigned in the employee's own organization -- qualifies.

begin;

do $$
begin
  if to_regclass('wfo.wfo_employee') is null
     or to_regprocedure('admin.fn_authorized_organizations()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org_or_ancestor(bigint,text[],text)') is null then
    raise exception '20260930312000 requires the canonical employee table and hierarchy-aware Administration authorization.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='admin' and table_name='user_role' and column_name='auth_user_id') then
    raise exception '20260930312000 requires admin.user_role.auth_user_id (auth-uuid identity core).';
  end if;
  if not exists (select 1 from admin.role where role_code = 'ADMIN' and organization_id is null)
     or not exists (select 1 from admin.role where role_code = 'ORG_ADMIN' and organization_id is null) then
    raise exception '20260930312000 requires the global ADMIN and ORG_ADMIN role templates to exist.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then
    raise exception '20260930312000 requires admin.fn_effective_organization_application(bigint,bigint).';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema='admin' and table_name='user_context' and column_name='active_application_id') then
    raise exception '20260930312000 requires admin.user_context.active_application_id.';
  end if;
end $$;

create or replace function admin.fn_administration_employee_directory()
returns table (
  employee_id uuid,
  employee_number text,
  auth_user_id uuid,
  legacy_app_user_id bigint,
  organization_id bigint,
  organization_name text,
  email text,
  display_name text,
  first_name text,
  last_name text,
  employment_status text,
  status boolean,
  account_state text,
  profile_image_path text,
  profile_image_updated_at timestamptz,
  created_at timestamptz,
  updated_at timestamptz
)
language plpgsql
stable
security definer
set search_path to 'admin', 'wfo', 'pg_temp'
as $function$
declare
  v_active_organization_id bigint := admin.fn_caller_organization_id();
  v_active_application_id bigint;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.' using errcode = '42501';
  end if;
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before Administration can be used.' using errcode = '42501';
  end if;
  if v_active_organization_id is null then
    return;
  end if;
  if not admin.fn_has_interface_privilege_in_org_or_ancestor(
    v_active_organization_id, array['APP_USERS']::text[], 'READ'
  ) then
    raise exception 'You do not have permission to view employees in the active organization.' using errcode = '42501';
  end if;

  -- Server-resolved, exactly like v_active_organization_id above -- no parameter carries this,
  -- so no caller can widen the directory to an application they are not actually working in.
  select uc.active_application_id into v_active_application_id
  from admin.user_context uc
  where uc.auth_user_id = auth.uid();

  if v_active_application_id is null then
    return;
  end if;

  return query
  with recursive
  authorized as (
    select distinct ao.organization_id
    from admin.fn_authorized_organizations() ao
  ),
  subtree as (
    select o.organization_id, array[o.organization_id]::bigint[] as visited, 0 as depth
    from admin.organization o
    where o.organization_id = v_active_organization_id and o.status = true
    union all
    select child.organization_id, st.visited || child.organization_id, st.depth + 1
    from subtree st
    join admin.organization child on child.parent_organization_id = st.organization_id
    where child.status = true
      and not child.organization_id = any(st.visited)
      and st.depth < 64
  ),
  scope as (
    select st.organization_id
    from subtree st
    join authorized az using (organization_id)
  )
  select
    e.employee_id,
    e.employee_number,
    e.auth_user_id,
    profile.user_id as legacy_app_user_id,
    e.organization_id,
    o.organization_name::text,
    e.work_email::text as email,
    concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.last_name), ''))::text as display_name,
    e.first_name::text,
    e.last_name::text,
    e.employment_status::text,
    (e.employment_status not in ('suspended', 'terminated') and coalesce(profile.status, true)) as status,
    case
      when e.auth_user_id is null then 'NO_LOGIN'
      when profile.user_id is null then 'LOGIN_PROFILE_MISSING'
      else coalesce(profile.account_state::text, 'UNKNOWN')
    end as account_state,
    e.profile_image_path::text,
    e.profile_image_updated_at,
    e.created_at,
    e.updated_at
  from wfo.wfo_employee e
  join scope s on s.organization_id = e.organization_id
  join admin.organization o on o.organization_id = e.organization_id
  left join lateral (
    select au.user_id, au.status, au.account_state
    from admin.app_user au
    where (e.auth_user_id is not null and au.auth_user_id = e.auth_user_id)
       or au.user_id = (
         select l.legacy_app_user_id
         from wfo.wfo_employee_backfill_log l
         where l.employee_id = e.employee_id
         limit 1
       )
    order by (e.auth_user_id is not null and au.auth_user_id = e.auth_user_id) desc, au.created_at desc
    limit 1
  ) profile on true
  where admin.fn_has_interface_privilege_in_org_or_ancestor(
    e.organization_id, array['APP_USERS']::text[], 'READ'
  )
  -- ⚠️ GOVERNANCE FILTER: the global System Administrator, or an Organization Administrator of
  --    their OWN organization -- resolved through auth_user_id, never employee_id or the legacy
  --    app_user_id bridge. An employee with no login (auth_user_id is null) can hold no role and
  --    is excluded outright without needing the EXISTS below to run.
  and e.auth_user_id is not null
  -- ⚠️ HARDENED: an active grant of an active, GLOBAL SEEDED role template (r.organization_id IS
  --    NULL) -- never an inactive grant, an inactive role, or an organization-owned custom role
  --    that happens to reuse the ADMIN/ORG_ADMIN code string.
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
  -- ⚠️ APPLICATION-ENTITLEMENT FILTER: the employee's OWN organization must be effectively
  --    entitled to the caller's active application. Reuses the existing ancestor-aware oracle
  --    rather than re-deriving inheritance here.
  and admin.fn_effective_organization_application(e.organization_id, v_active_application_id)
  order by e.created_at desc, e.employee_id;
end;
$function$;

comment on function admin.fn_administration_employee_directory() is
  'Canonical employee directory for Administration. Scope is the active authorized organization subtree. Login profile id is transitional and is returned only for existing access/password controls.';

revoke all on function admin.fn_administration_employee_directory() from public, anon, service_role;
grant execute on function admin.fn_administration_employee_directory() to authenticated;

do $$
declare
  v_definition text := pg_get_functiondef('admin.fn_administration_employee_directory()'::regprocedure);
begin
  if v_definition not like '%from wfo.wfo_employee e%' then
    raise exception '20260930312000 post-condition failed: directory is not sourced from wfo.wfo_employee.';
  end if;
  if has_function_privilege('anon', 'admin.fn_administration_employee_directory()', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_administration_employee_directory()', 'EXECUTE') then
    raise exception '20260930312000 post-condition failed: an unintended role can execute the directory.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_administration_employee_directory()', 'EXECUTE') then
    raise exception '20260930312000 post-condition failed: authenticated cannot execute the directory.';
  end if;
  if v_definition not like '%r.role_code in (''ADMIN'', ''ORG_ADMIN'')%' then
    raise exception '20260930312000 post-condition failed: the governance role filter (ADMIN/ORG_ADMIN only) is missing.';
  end if;
  if v_definition not like '%r.status = true%' or v_definition not like '%r.organization_id is null%' then
    raise exception '20260930312000 post-condition failed: the role filter does not require an active, global (non-organization-owned) role template.';
  end if;
  if v_definition not like '%ur.auth_user_id = e.auth_user_id%' then
    raise exception '20260930312000 post-condition failed: the role filter is not joined through auth_user_id.';
  end if;
  if v_definition like '%employee_id = ur%' or v_definition like '%ur.employee_id%' then
    raise exception '20260930312000 post-condition failed: employee_id must never be used as an authorization key.';
  end if;
  if v_definition not like '%admin.fn_effective_organization_application(e.organization_id, v_active_application_id)%' then
    raise exception '20260930312000 post-condition failed: the application-entitlement filter is missing.';
  end if;
  if v_definition not like '%uc.active_application_id%' then
    raise exception '20260930312000 post-condition failed: the active application is not resolved from admin.user_context.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

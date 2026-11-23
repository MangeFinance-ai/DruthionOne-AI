-- ⚠️ DO NOT APPLY AS WRITTEN (2026-10-06). Superseded by the staged app_user decommissioning plan (docs/APP-USER-DECOMMISSION-PLAN.md): this body still joins admin.app_user for the profile; it is re-based in Stage 5.
-- Druthion One -- Administration > Employees: EXACT-organization scope, and no dependence on the user's active application.
--
-- TWO DEFECTS IN THE LIVE BODY (read from pg_proc 2026-10-06; the 20260930312000 file is not the authority):
--   1. It returned NO ROWS whenever admin.user_context.active_application_id was NULL -- i.e. exactly the state a user is in after switching
--      organization ("Select application"). The page said "No employees have been created yet" for an organization that has an administrator.
--   2. It built a RECURSIVE SUBTREE under the active organization and returned every authorized descendant's administrators, so an ordinary
--      LLC context could list people of other companies.
--
-- NOW: the list is exactly the ACTIVE organization's administrators. The entitlement check is against the Administration application itself
-- (ROOT -- the application this screen belongs to), not whichever application the user happens to have selected. A platform-wide list exists
-- only as an EXPLICIT argument, p_platform_wide => true, and only for a confirmed System Administrator (admin.fn_user_holds_admin_role) whose
-- active organization is the provider root; anyone else who asks for it gets an error, never a quietly narrower list.
--
-- The governance filter (an ACTIVE grant of the GLOBAL ADMIN / ORG_ADMIN template in the employee's own organization) is unchanged: this screen
-- lists who ADMINISTERS the organization, which is what it was built to show. It is NOT the WFO employee directory.
--
-- Reversible: supabase/rollbacks/20261006120000_administration_directory_exact_scope_rollback.sql
begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_administration_employee_directory()') is null then
    raise exception '20261006120000 expects the zero-argument directory to exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_user_holds_admin_role(uuid)') is null or to_regprocedure('admin.fn_provider_organization_id()') is null
     or to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then
    raise exception '20261006120000 requires the UUID admin predicate, the provider lookup and the entitlement oracle. Nothing was changed.';
  end if;
  if (select count(*) from admin.application where application_code = 'ROOT') <> 1 then
    raise exception '20261006120000 requires exactly one ROOT (Administration) application. Nothing was changed.';
  end if;
end $preflight$;

-- A default-valued parameter would make f() ambiguous against f(boolean), so the old overload goes first.
drop function admin.fn_administration_employee_directory();

create function admin.fn_administration_employee_directory(p_platform_wide boolean default false)
returns table(employee_id uuid, employee_number text, auth_user_id uuid, legacy_app_user_id bigint, organization_id bigint, organization_name text,
              email text, display_name text, first_name text, last_name text, employment_status text, status boolean, account_state text,
              profile_image_path text, profile_image_updated_at timestamptz, created_at timestamptz, updated_at timestamptz)
language plpgsql
stable
security definer
set search_path to 'admin', 'wfo', 'pg_temp'
as $function$
declare
  v_active_organization_id bigint := admin.fn_caller_organization_id();
  v_root_application_id    bigint;
  v_platform               boolean := coalesce(p_platform_wide, false);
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
  if not admin.fn_has_interface_privilege_in_org_or_ancestor(v_active_organization_id, array['APP_USERS']::text[], 'READ') then
    raise exception 'You do not have permission to view employees in the active organization.' using errcode = '42501';
  end if;

  -- EXPLICIT platform-wide mode: confirmed System Administrator AND the provider root as the active organization. Never inferred.
  if v_platform and not (admin.fn_user_holds_admin_role(auth.uid()) and v_active_organization_id = admin.fn_provider_organization_id()) then
    raise exception 'The platform-wide employee list is available only to a System Administrator working in the provider organization.' using errcode = '42501';
  end if;

  select a.application_id into v_root_application_id from admin.application a where a.application_code = 'ROOT';

  return query
  with recursive
  authorized as (
    select distinct ao.organization_id from admin.fn_authorized_organizations() ao
  ),
  subtree as (
    select o.organization_id, array[o.organization_id]::bigint[] as visited, 0 as depth
    from admin.organization o
    where o.organization_id = v_active_organization_id and o.status = true
    union all
    select child.organization_id, st.visited || child.organization_id, st.depth + 1
    from subtree st
    join admin.organization child on child.parent_organization_id = st.organization_id
    where v_platform                       -- the descent only exists in the explicit platform-wide mode
      and child.status = true
      and not child.organization_id = any(st.visited)
      and st.depth < 64
  ),
  scope as (
    select st.organization_id
    from subtree st
    join authorized az using (organization_id)
  )
  select
    e.employee_id, e.employee_number, e.auth_user_id, profile.user_id as legacy_app_user_id, e.organization_id, o.organization_name::text,
    e.work_email::text as email,
    concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.last_name), ''))::text as display_name,
    e.first_name::text, e.last_name::text, e.employment_status::text,
    (e.employment_status not in ('suspended', 'terminated') and coalesce(profile.status, true)) as status,
    case
      when e.auth_user_id is null then 'NO_LOGIN'
      when profile.user_id is null then 'LOGIN_PROFILE_MISSING'
      else coalesce(profile.account_state::text, 'UNKNOWN')
    end as account_state,
    e.profile_image_path::text, e.profile_image_updated_at, e.created_at, e.updated_at
  from wfo.wfo_employee e
  join scope s on s.organization_id = e.organization_id
  join admin.organization o on o.organization_id = e.organization_id
  left join lateral (
    select au.user_id, au.status, au.account_state
    from admin.app_user au
    where (e.auth_user_id is not null and au.auth_user_id = e.auth_user_id)
       or au.user_id = (select l.legacy_app_user_id from wfo.wfo_employee_backfill_log l where l.employee_id = e.employee_id limit 1)
    order by (e.auth_user_id is not null and au.auth_user_id = e.auth_user_id) desc, au.created_at desc
    limit 1
  ) profile on true
  where admin.fn_has_interface_privilege_in_org_or_ancestor(e.organization_id, array['APP_USERS']::text[], 'READ')
  -- GOVERNANCE FILTER, unchanged: an ACTIVE grant of the GLOBAL ADMIN / ORG_ADMIN template in the employee's OWN organization, by auth_user_id.
  and e.auth_user_id is not null
  and exists (
    select 1
    from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id
    where ur.auth_user_id = e.auth_user_id and ur.organization_id = e.organization_id
      and ur.status = true and r.status = true and r.organization_id is null and r.role_code in ('ADMIN', 'ORG_ADMIN')
  )
  -- ENTITLEMENT: the employee's organization must be effectively entitled to ADMINISTRATION (ROOT) -- not to the caller's selected application.
  and admin.fn_effective_organization_application(e.organization_id, v_root_application_id)
  order by e.created_at desc, e.employee_id;
end;
$function$;

revoke all on function admin.fn_administration_employee_directory(boolean) from public, anon, service_role;
grant execute on function admin.fn_administration_employee_directory(boolean) to authenticated;

do $postcheck$
declare v_src text := pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure);
begin
  if v_src like '%active_application_id%' then raise exception '20261006120000 post-condition failed: the directory must not depend on the active application.'; end if;
  if v_src not like '%where v_platform%' then raise exception '20261006120000 post-condition failed: the subtree descent is not gated on the explicit platform-wide flag.'; end if;
  if to_regprocedure('admin.fn_administration_employee_directory()') is not null then raise exception '20261006120000 post-condition failed: the old zero-argument overload still exists.'; end if;
  if has_function_privilege('anon', 'admin.fn_administration_employee_directory(boolean)', 'execute') then raise exception '20261006120000 post-condition failed: anon can execute the directory.'; end if;
  if not has_function_privilege('authenticated', 'admin.fn_administration_employee_directory(boolean)', 'execute') then raise exception '20261006120000 post-condition failed: authenticated cannot execute the directory.'; end if;
end $postcheck$;

commit;
notify pgrst, 'reload schema';

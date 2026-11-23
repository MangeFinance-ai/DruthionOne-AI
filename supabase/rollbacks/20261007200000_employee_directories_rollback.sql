-- Rollback for 20261007200000_employee_directories.sql: drops the two UUID-native directories and restores the exact prior Administration function
-- (which reads admin.app_user, so this rollback is only meaningful while that table exists). wfo.fn_employee_directory did not exist before this migration.
begin;
drop function if exists wfo.fn_employee_directory(boolean);
drop function if exists admin.fn_administration_employee_directory(boolean);
CREATE OR REPLACE FUNCTION admin.fn_administration_employee_directory()
 RETURNS TABLE(employee_id uuid, employee_number text, auth_user_id uuid, legacy_app_user_id bigint, organization_id bigint, organization_name text, email text, display_name text, first_name text, last_name text, employment_status text, status boolean, account_state text, profile_image_path text, profile_image_updated_at timestamp with time zone, created_at timestamp with time zone, updated_at timestamp with time zone)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'pg_temp'
AS $function$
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
revoke all on function admin.fn_administration_employee_directory() from public, anon, service_role;
grant execute on function admin.fn_administration_employee_directory() to authenticated;
commit;
notify pgrst, 'reload schema';

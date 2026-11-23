-- Druthion One -- STAGE 5 of the admin.app_user decommissioning: the two Employees directories, UUID-native, EXACT organization by default. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
--   admin.fn_administration_employee_directory(p_platform_wide boolean default false)   (Administration > Employees; replaces the zero-argument function)
--   wfo.fn_employee_directory(p_platform_wide boolean default false)                    (Workforce > Employees)
--
-- DEFECTS IN THE LIVE ADMINISTRATION FUNCTION (read from pg_proc 2026-10-06): it returned NOTHING while admin.user_context.active_application_id was NULL (exactly the state after an
-- organization switch -- "No employees have been created yet" for an organization that has an administrator), and it walked a RECURSIVE SUBTREE under the active organization so an
-- ordinary company context could list another company's administrators. Both are removed:
--   * the list is exactly the ACTIVE organization (from the caller's own context); ROOT (Administration) -- not whichever application is selected -- must be effectively provisioned to it;
--   * the descent into descendant organizations exists ONLY with p_platform_wide => true, and only for a confirmed global ADMIN whose active organization is the provider root; any other
--     caller who asks for it gets an error, never a silently narrower list;
--   * no admin.app_user: the person is the employee record; account_state is derived from the Auth account (NO_LOGIN | LOGIN_DISABLED | PENDING_ACTIVATION | PASSWORD_CHANGE_REQUIRED | ACTIVE).
-- The Administration list keeps its governance filter: an ACTIVE grant of the GLOBAL ADMIN / ORG_ADMIN template in the employee's own organization (who ADMINISTERS the organization).
-- The WFO list is every employee of the active organization (the previous behaviour of the screen), with the same explicit platform-wide mode (administrators of descendants entitled to WFO).
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_global_admin_principal(uuid)') is null or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_authorized_organizations()') is null then
    raise exception '20261007200000 requires the cutover foundation and the existing organization helpers. Nothing was changed.';
  end if;
end $pre$;

drop function if exists admin.fn_administration_employee_directory();
create function admin.fn_administration_employee_directory(p_platform_wide boolean default false)
returns table(employee_id uuid, employee_number text, auth_user_id uuid, organization_id bigint, organization_name text, email text, display_name text, first_name text, last_name text,
              employment_status text, status boolean, account_state text, profile_image_path text, profile_image_updated_at timestamptz, created_at timestamptz, updated_at timestamptz)
language plpgsql stable security definer set search_path = admin, wfo, auth, pg_temp as $fn$
declare
  v_org  bigint := admin.fn_caller_organization_id();
  v_root bigint;
  v_all  boolean := coalesce(p_platform_wide, false);
begin
  if auth.uid() is null then raise exception 'Authentication is required.' using errcode = '42501'; end if;
  if admin.fn_session_must_change_password() is true then raise exception 'Password change is required before Administration can be used.' using errcode = '42501'; end if;
  if v_org is null then return; end if;
  if not admin.fn_has_interface_privilege_in_org_or_ancestor(v_org, array['APP_USERS']::text[], 'READ') then
    raise exception 'You do not have permission to view employees in the active organization.' using errcode = '42501';
  end if;
  if v_all and not (admin.fn_global_admin_principal(auth.uid()) and v_org = admin.fn_provider_organization_id()) then
    raise exception 'The platform-wide employee list is available only to a System Administrator working in the provider organization.' using errcode = '42501';
  end if;
  select a.application_id into v_root from admin.application a where a.application_code = 'ROOT';

  return query
  with recursive authorized as (select distinct ao.organization_id from admin.fn_authorized_organizations() ao),
  subtree as (
    select o.organization_id, array[o.organization_id]::bigint[] as visited, 0 as depth from admin.organization o where o.organization_id = v_org and o.status = true
    union all
    select c.organization_id, st.visited || c.organization_id, st.depth + 1 from subtree st join admin.organization c on c.parent_organization_id = st.organization_id
    where v_all and c.status = true and not c.organization_id = any(st.visited) and st.depth < 64
  ),
  scope as (select st.organization_id from subtree st join authorized az using (organization_id))
  select e.employee_id, e.employee_number, e.auth_user_id, e.organization_id, o.organization_name::text,
         coalesce(e.work_email, u.email)::text,
         coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name))::text,
         e.first_name::text, e.last_name::text, e.employment_status::text,
         (admin.fn_employee_status_permits_access(e.employment_status) and admin.fn_auth_account_usable(e.auth_user_id)) as status,
         case when e.auth_user_id is null then 'NO_LOGIN'
              when not admin.fn_auth_account_usable(e.auth_user_id) then 'LOGIN_DISABLED'
              when exists (select 1 from admin.user_invitation i where i.auth_user_id = e.auth_user_id and i.used_at is null and i.cancelled_at is null and i.superseded_at is null and i.expires_at > now()) then 'PENDING_ACTIVATION'
              when coalesce(u.raw_app_meta_data ->> 'must_change_password', 'false') = 'true' then 'PASSWORD_CHANGE_REQUIRED'
              else 'ACTIVE' end,
         e.profile_image_path::text, e.profile_image_updated_at, e.created_at, e.updated_at
  from wfo.wfo_employee e
  join scope s on s.organization_id = e.organization_id
  join admin.organization o on o.organization_id = e.organization_id
  left join auth.users u on u.id = e.auth_user_id and u.deleted_at is null
  where admin.fn_has_interface_privilege_in_org_or_ancestor(e.organization_id, array['APP_USERS']::text[], 'READ')
    and e.auth_user_id is not null
    and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                where ur.auth_user_id = e.auth_user_id and ur.organization_id = e.organization_id and ur.status = true and r.status = true
                  and r.organization_id is null and r.role_code in ('ADMIN', 'ORG_ADMIN'))
    and admin.fn_effective_organization_application(e.organization_id, v_root)
  order by e.created_at desc, e.employee_id;
end;
$fn$;
revoke all on function admin.fn_administration_employee_directory(boolean) from public, anon, service_role;
grant execute on function admin.fn_administration_employee_directory(boolean) to authenticated;

drop function if exists wfo.fn_employee_directory();
create function wfo.fn_employee_directory(p_platform_wide boolean default false)
returns table(employee_id uuid, organization_id bigint, organization_name text, employee_number text, first_name text, middle_name text, last_name text, preferred_name text,
              work_email text, work_phone text, title text, department_id uuid, job_id uuid, manager_employee_id uuid, employment_type text, employment_status text, hire_date date,
              work_location_id uuid, work_location text, auth_user_id uuid, profile_image_path text, profile_image_updated_at timestamptz, created_at timestamptz, updated_at timestamptz)
language plpgsql stable security definer set search_path = wfo, admin, pg_temp as $fn$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_wfo bigint;
  v_all boolean := coalesce(p_platform_wide, false);
begin
  if auth.uid() is null then raise exception 'Authentication is required.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  if v_org is null then return; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'READ') then
    raise exception 'You do not have permission to view employees in the active organization.' using errcode = '42501';
  end if;
  if v_all and not (admin.fn_global_admin_principal(auth.uid()) and v_org = admin.fn_provider_organization_id()) then
    raise exception 'The platform-wide employee list is available only to a System Administrator working in the provider organization.' using errcode = '42501';
  end if;
  select a.application_id into v_wfo from admin.application a where a.application_code = 'WFO';

  return query
  with recursive subtree as (
    select o.organization_id, array[o.organization_id]::bigint[] as visited, 0 as depth from admin.organization o where o.organization_id = v_org and o.status = true
    union all
    select c.organization_id, st.visited || c.organization_id, st.depth + 1 from subtree st join admin.organization c on c.parent_organization_id = st.organization_id
    where v_all and c.status = true and not c.organization_id = any(st.visited) and st.depth < 64
  )
  select e.employee_id, e.organization_id, o.organization_name::text, e.employee_number, e.first_name::text, e.middle_name::text, e.last_name::text, e.preferred_name::text,
         e.work_email::text, e.work_phone::text, e.title::text, e.department_id, e.job_id, e.manager_employee_id, e.employment_type::text, e.employment_status::text, e.hire_date,
         e.work_location_id, e.work_location::text, e.auth_user_id, e.profile_image_path::text, e.profile_image_updated_at, e.created_at, e.updated_at
  from wfo.wfo_employee e
  join subtree s on s.organization_id = e.organization_id
  join admin.organization o on o.organization_id = e.organization_id
  where (e.organization_id = v_org or (
          -- only in the explicit platform-wide mode, and only people who ADMINISTER an organization that is effectively entitled to Workforce Ops
          v_all and e.auth_user_id is not null and admin.fn_effective_organization_application(e.organization_id, v_wfo)
          and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
                      where ur.auth_user_id = e.auth_user_id and ur.organization_id = e.organization_id and ur.status = true and r.status = true
                        and r.organization_id is null and r.role_code in ('ADMIN', 'ORG_ADMIN'))))
  order by e.first_name, e.employee_id;
end;
$fn$;
revoke all on function wfo.fn_employee_directory(boolean) from public, anon, service_role;
grant execute on function wfo.fn_employee_directory(boolean) to authenticated;

do $post$
begin
  if pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure) ~ 'app_user|active_application_id' then raise exception '20261007200000 post-condition failed: the Administration directory still reads app_user or the active application.'; end if;
  if pg_get_functiondef('wfo.fn_employee_directory(boolean)'::regprocedure) ~ 'app_user' then raise exception '20261007200000 post-condition failed: the WFO directory reads app_user.'; end if;
  if to_regprocedure('admin.fn_administration_employee_directory()') is not null or to_regprocedure('wfo.fn_employee_directory()') is not null then raise exception '20261007200000 post-condition failed: an old zero-argument overload remains.'; end if;
end $post$;
commit;
notify pgrst, 'reload schema';

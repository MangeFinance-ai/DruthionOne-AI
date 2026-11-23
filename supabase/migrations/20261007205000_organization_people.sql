-- Druthion One -- STAGE 5b of the admin.app_user decommissioning: the people of ONE organization, from memberships and employee records. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
--   admin.fn_organization_people(p_organization_id bigint)
--
-- The pickers behind Assign Access, Remove Access, User Assignments, Preview Access, the role form and impersonation used to SELECT admin.app_user with an OR over the primary
-- organization and memberships. That list is now this one function: every identity holding an ACTIVE membership of the organization, with its employee record there (name, number,
-- status) and its login email -- by auth_user_id, never a numeric id.
-- AUTHORITY is the same as reading memberships: the caller must be a confirmed administrator of the organization, or (organization accessible AND holding READ on the user-management
-- interfaces there or at an ancestor). An organization the caller cannot administer raises 42501; there is no unfiltered mode and no organization parameter widening the scope.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)') is null or to_regprocedure('admin.fn_can_access_organization(bigint)') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org_or_ancestor(bigint,text[],text)') is null then
    raise exception '20261007205000 requires the existing organization authority helpers. Nothing was changed.';
  end if;
end $pre$;

create or replace function admin.fn_organization_people(p_organization_id bigint)
returns table(auth_user_id uuid, employee_id uuid, employee_number text, display_name text, email text, employment_status text, status boolean, is_primary boolean,
              profile_image_path text, profile_image_updated_at timestamptz)
language plpgsql stable security definer set search_path = admin, wfo, auth, pg_temp as $fn$
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '42501';
  end if;
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;
  if p_organization_id is null then return; end if;
  if not (admin.fn_is_confirmed_administrator_in_org(p_organization_id)
          or (admin.fn_can_access_organization(p_organization_id)
              and admin.fn_has_interface_privilege_in_org_or_ancestor(p_organization_id, array['APP_USERS','USER_ROLES','ACCESS_CONTROL','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS']::text[], 'READ'))) then
    raise exception 'You do not have permission to view the people of this organization.' using errcode = '42501';
  end if;
  return query
  select uo.auth_user_id, e.employee_id, e.employee_number,
         coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name), admin.fn_display_name_for(uo.auth_user_id, p_organization_id), u.email::text),
         coalesce(e.work_email, u.email)::text,
         e.employment_status::text,
         (uo.status and admin.fn_auth_account_usable(uo.auth_user_id) and coalesce(admin.fn_employee_status_permits_access(e.employment_status), admin.fn_global_admin_principal(uo.auth_user_id))),
         uo.is_primary, e.profile_image_path::text, e.profile_image_updated_at
  from admin.user_organization uo
  join auth.users u on u.id = uo.auth_user_id and u.deleted_at is null
  left join wfo.wfo_employee e on e.auth_user_id = uo.auth_user_id and e.organization_id = uo.organization_id
  where uo.organization_id = p_organization_id and uo.status = true
  order by 4, uo.auth_user_id;
end;
$fn$;
revoke all on function admin.fn_organization_people(bigint) from public, anon;
grant execute on function admin.fn_organization_people(bigint) to authenticated;

do $post$ begin
  if pg_get_functiondef('admin.fn_organization_people(bigint)'::regprocedure) ~ 'app_user' then raise exception '20261007205000 post-condition failed: fn_organization_people reads app_user.'; end if;
end $post$;
commit;
notify pgrst, 'reload schema';

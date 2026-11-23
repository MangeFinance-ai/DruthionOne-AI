-- Rollback for 20260930100000_subtree_app_user_visibility.sql
--
-- Restores fn_can_view_app_user and admin.user_organization's SELECT policy to their exact
-- pre-change, exact-organization-only bodies (captured live from ftvphmlllttgtpmmgzvp before this
-- migration was written), and drops fn_has_interface_privilege_in_org_or_ancestor.
--
-- ⚠️ RUNNING THIS RE-BREAKS SUBTREE APP USER VISIBILITY FOR EVERYONE EXCEPT PLATFORM ROOT. A
--    parent organization's administrator will once again be unable to see a single user
--    belonging to an authorized descendant organization. Only run this if the visibility change
--    itself needs backing out.

begin;

set local check_function_bodies = off;

create or replace function admin.fn_can_view_app_user(p_target_user_id bigint, p_target_primary_organization_id bigint, p_interface_codes text[])
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    admin.fn_has_interface_privilege_in_org(p_target_primary_organization_id, p_interface_codes, 'READ')
    or exists (
      select 1 from admin.user_role ur
      where ur.user_id = p_target_user_id and ur.status = true
        and admin.fn_has_interface_privilege_in_org(ur.organization_id, p_interface_codes, 'READ')
    );
$function$;

revoke all on function admin.fn_can_view_app_user(bigint, bigint, text[]) from public;
grant execute on function admin.fn_can_view_app_user(bigint, bigint, text[]) to authenticated;

drop policy if exists user_organization_select on admin.user_organization;
create policy user_organization_select on admin.user_organization
  for select
  using (
    (user_id = admin.fn_caller_user_id())
    or admin.fn_is_confirmed_administrator_in_org(organization_id)
    or (
      admin.fn_can_access_organization(organization_id)
      and admin.fn_has_interface_privilege_in_org(organization_id, array['APP_USERS', 'USER_ROLES', 'ACCESS_CONTROL'], 'READ')
    )
  );

drop function if exists admin.fn_has_interface_privilege_in_org_or_ancestor(bigint, text[], text);

commit;

notify pgrst, 'reload schema';

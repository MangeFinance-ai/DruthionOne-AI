-- Rollback for 20260926130000_platform_root_tenant_scope_boundary.sql
--
-- ⚠️ RESTORES PLATFORM ROOT'S UNSCOPED CROSS-TENANT BYPASS. After this runs, a confirmed
--    administrator again gets full CRUD on every active interface in every organization
--    (app_user, user_role, user_organization, role, role_interface_privilege included), and
--    admin.fn_move_organization_sibling and the two sibling-order unique indexes are dropped.
--    Restores each function/policy to the exact body captured live immediately before
--    20260926130000 was written.

begin;

set local check_function_bodies = off;

-- PART 1 -- fn_effective_interface_privileges: drop the DRUTHION_PLATFORM scope from the
-- admin-bypass arm.
create or replace function admin.fn_effective_interface_privileges(p_user_id bigint, p_organization_id bigint)
returns table(interface_id bigint, privilege_id bigint)
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with granted as (
    select distinct ur.interface_id, rip.privilege_id
    from admin.user_role ur
    join admin.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    where ur.user_id = p_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  )
  select g.interface_id, g.privilege_id
  from granted g
  join admin.privilege p on p.privilege_id = g.privilege_id
  where p.privilege_code <> 'FULL_ACCESS'
  union
  select g.interface_id, cp.privilege_id
  from granted g
  join admin.privilege p on p.privilege_id = g.privilege_id
  join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
  where p.privilege_code = 'FULL_ACCESS'
  union
  select ai.interface_id, cp.privilege_id
  from admin.application_interface ai
  cross join admin.privilege cp
  where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    and ai.status = true
    and admin.fn_user_holds_admin_role(p_user_id);
$function$;

-- PART 2 -- fn_all_active_interfaces_as_grants: back to the unscoped zero-arg form.
drop function if exists admin.fn_all_active_interfaces_as_grants(bigint);

create function admin.fn_all_active_interfaces_as_grants()
returns table(interface_id bigint, privilege_id bigint)
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select ai.interface_id, cp.privilege_id
  from admin.application_interface ai
  cross join admin.privilege cp
  where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    and ai.status = true
    and admin.fn_is_confirmed_administrator();
$function$;

grant execute on function admin.fn_all_active_interfaces_as_grants() to authenticated;

-- PART 3 -- Direct bypass functions, restored verbatim.
create or replace function admin.fn_can_manage_user_organization(p_organization_id bigint, p_privilege_code text)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    p_organization_id is not null
    and (
      admin.fn_is_confirmed_administrator()
      or (
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['APP_USERS', 'ACCESS_CONTROL'], upper(p_privilege_code))
      )
    );
$function$;

create or replace function admin.fn_can_create_role(p_organization_id bigint, p_application_id bigint)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    admin.fn_is_confirmed_administrator()
    or (
      p_organization_id is not null
      and admin.fn_can_access_organization(p_organization_id)
      and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ROLES'], 'CREATE')
      and exists (select 1 from admin.application a where a.application_id = p_application_id and a.status = true)
      and exists (select 1 from admin.organization_application oa where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true)
    );
$function$;

create or replace function admin.fn_can_manage_role(p_role_id bigint, p_privilege_code text)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    admin.fn_is_confirmed_administrator()
    or exists (
      select 1
      from admin.role r
      where r.role_id = p_role_id
        and r.organization_id is not null
        and admin.fn_can_access_organization(r.organization_id)
        and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLES'], upper(p_privilege_code))
    );
$function$;

create or replace function admin.fn_can_manage_role_interface_privilege(p_role_id bigint, p_privilege_code text)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    admin.fn_is_confirmed_administrator()
    or exists (
      select 1
      from admin.role r
      where r.role_id = p_role_id
        and r.status = true
        and r.organization_id is not null
        and admin.fn_can_access_organization(r.organization_id)
        and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], upper(p_privilege_code))
    );
$function$;

-- PART 4 -- RLS policies, restored to their 20260926120000-era text (organization-agnostic
-- admin bypass, ADMIN-role guard preserved).
drop policy if exists user_organization_select on admin.user_organization;
create policy user_organization_select on admin.user_organization for select to authenticated
using (
  (user_id = admin.fn_caller_user_id())
  or admin.fn_is_confirmed_administrator()
  or (admin.fn_can_access_organization(organization_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['APP_USERS', 'USER_ROLES', 'ACCESS_CONTROL'], 'READ'))
);

drop policy if exists user_role_select on admin.user_role;
create policy user_role_select on admin.user_role for select to authenticated
using (
  (user_id = admin.fn_caller_user_id())
  or admin.fn_is_confirmed_administrator()
  or (admin.fn_can_access_organization(organization_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS', 'ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'READ'))
);

drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
with check (
  admin.fn_is_valid_user_role_assignment(user_id, role_id, organization_id, application_id, module_id, interface_id)
  and (admin.fn_is_confirmed_administrator() or (admin.fn_can_access_organization(organization_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE')))
  and (admin.fn_is_confirmed_administrator() or not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN'))
);

drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
using (
  admin.fn_is_confirmed_administrator()
  or (
    admin.fn_can_access_organization(organization_id)
    and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
    and not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
)
with check (
  admin.fn_is_valid_user_role_assignment(user_id, role_id, organization_id, application_id, module_id, interface_id)
  and (
    admin.fn_is_confirmed_administrator()
    or (
      admin.fn_can_access_organization(organization_id)
      and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
      and not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
    )
  )
);

drop policy if exists user_role_delete on admin.user_role;
create policy user_role_delete on admin.user_role for delete to authenticated
using (
  admin.fn_is_confirmed_administrator()
  or (
    admin.fn_can_access_organization(organization_id)
    and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'DELETE')
    and not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
);

-- PART 5 -- Drop what this migration added.
drop function if exists admin.fn_move_organization_sibling(bigint, text);
drop index if exists admin.uq_organization_root_display_order;
drop index if exists admin.uq_organization_child_display_order;
drop function if exists admin.fn_is_confirmed_administrator_in_org(bigint);

do $$
begin
  raise warning 'Platform Root tenant-scope boundary rolled back -- unscoped cross-organization administrator bypass is active again.';
end $$;

commit;

notify pgrst, 'reload schema';

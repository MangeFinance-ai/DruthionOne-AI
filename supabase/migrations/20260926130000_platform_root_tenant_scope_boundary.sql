-- Druthion One -- confine Platform Root's automatic bypass to Druthion Platform Operations;
-- add the missing admin.fn_move_organization_sibling; enforce sibling-order uniqueness.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- 20260926120000_system_administrator_full_access.sql (this session, earlier) taught
-- admin.fn_effective_interface_privileges() to grant a confirmed administrator every active
-- interface with full CRUD, for ANY p_organization_id -- so the operator's Root account could
-- edit the shared Application/Role/Privilege registry. That fix was correct for the registry,
-- but the same function backs admin.fn_has_interface_privilege_in_org(), which every ordinary
-- organization-scoped policy also calls. The result: Platform Root's virtual full-access grant
-- leaked into every customer organization's app_user/user_role/user_organization/role tables.
-- Confirmed live: Platform Root sees App User create/edit/delete controls while viewing
-- Organization A, and the sign-in-time grant loader (fn_all_active_interfaces_as_grants(),
-- called from src/features/auth/services/grants.service.ts with the active organization
-- discarded) reproduces the same leak on the frontend read path.
--
-- Separately, several authorization functions predate that migration and carry their OWN,
-- independent "OR admin.fn_is_confirmed_administrator()" bypass -- unconditional, with no
-- reference to which organization is being written. fn_can_manage_user_organization (gates
-- admin.app_user and admin.user_organization writes), fn_can_create_role, fn_can_manage_role,
-- fn_can_manage_role_interface_privilege, and the user_role_select/insert/update/delete and
-- user_organization_select RLS policies all have this shape. None of these route through
-- fn_effective_interface_privileges for the admin case, so fixing that function alone does not
-- close them.
--
-- This migration draws one boundary and applies it everywhere the pattern appears:
--   - Platform Root keeps unconditional, cross-organization authority over organization
--     lifecycle (create/update/delete/suspend -- fn_can_create_organization,
--     fn_can_update_organization, fn_can_delete_organization, the organization RLS policies),
--     organization_application provisioning, the platform-global interface/role/privilege
--     registry (application*, privilege, role_interface_privilege via fn_has_any_interface_privilege
--     -- unchanged), and global (organization_id IS NULL) role templates. These are the
--     platform/control-plane actions section 1 of the confirmed product model lists as Platform
--     Root's job, and none of them are touched here.
--   - Platform Root's bypass for organization-SCOPED OPERATIONAL data -- app_user,
--     user_organization, user_role, and an organization-owned role's own definition/grants --
--     now requires the target organization_id to BE Druthion Platform Operations
--     (organization_code = 'DRUTHION_PLATFORM'). Outside that organization, Platform Root falls
--     through to the same fn_has_interface_privilege_in_org(organization_id, ...) check any
--     other caller would need -- i.e. an explicit user_role grant IN that organization, which
--     Platform Root does not hold after initial owner provisioning.
--
-- Also creates admin.fn_move_organization_sibling(bigint, text): reported live as
-- "Could not find the function admin.fn_move_organization_sibling(...) in the schema cache".
-- supabase/migrations/20260916100000_organization_display_order.sql defines it, but only under
-- schema admin, and admin.fn_move_organization_sibling does not exist live
-- either -- this specific migration was never applied to this project (admin.organization's own
-- display_order column reached this database through a different path and already carries real
-- data, verified live). Recreated here under admin, with the org-BOUND authorization
-- fn_has_interface_privilege_in_org already establishes elsewhere in this file, not the
-- org-agnostic fn_has_any_interface_privilege the admin-schema original used (that
-- shape is exactly the cross-tenant class of bug 20260926110000_user_role_organization_binding.sql
-- closed for user_role -- reordering one organization's own children must not be authorized by
-- privilege held in a caller's unrelated organization). The two partial unique indexes
-- PART 3 of that same never-applied file describes are added for real here too; admin.organization
-- currently has no such constraint despite the column's own comment claiming one.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260926130000_platform_root_tenant_scope_boundary_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight. Verified against live state immediately before writing this file.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_effective_interface_privileges(bigint, bigint)') is null then
    raise exception 'admin.fn_effective_interface_privileges(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_all_active_interfaces_as_grants()') is null then
    raise exception 'admin.fn_all_active_interfaces_as_grants() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_manage_user_organization(bigint, text)') is null then
    raise exception 'admin.fn_can_manage_user_organization(bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_create_role(bigint, bigint)') is null then
    raise exception 'admin.fn_can_create_role(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_manage_role(bigint, text)') is null then
    raise exception 'admin.fn_can_manage_role(bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_manage_role_interface_privilege(bigint, text)') is null then
    raise exception 'admin.fn_can_manage_role_interface_privilege(bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_user_holds_admin_role(bigint)') is null then
    raise exception 'admin.fn_user_holds_admin_role(bigint) does not exist. Nothing was changed.';
  end if;
  if to_regclass('admin.organization') is null then
    raise exception 'admin.organization does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.organization where organization_code = 'DRUTHION_PLATFORM' and parent_organization_id is null) then
    raise exception 'No root organization with organization_code = DRUTHION_PLATFORM exists. Nothing was changed.';
  end if;
  if exists (
    select parent_organization_id, display_order, count(*) from admin.organization
    group by parent_organization_id, display_order having count(*) > 1
  ) then
    raise exception 'At least one sibling group already shares a display_order -- the new unique indexes would fail. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- New helper: is the caller a confirmed administrator, scoped to acting on
-- Druthion Platform Operations specifically. Internal building block, not client-facing.
-- ============================================================================
create or replace function admin.fn_is_confirmed_administrator_in_org(p_organization_id bigint)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    admin.fn_is_confirmed_administrator()
    and exists (
      select 1 from admin.organization o
      where o.organization_id = p_organization_id
        and o.organization_code = 'DRUTHION_PLATFORM'
        and o.parent_organization_id is null
        and o.status = true
    );
$function$;

-- ⚠️ MUST be callable by authenticated, not internal-only like fn_user_holds_admin_role. Every
--    caller below (fn_can_manage_user_organization, the user_role/user_organization policies,
--    etc.) invokes it through a SQL-language SECURITY DEFINER wrapper, and those nested calls
--    are permission-checked against the CALLING role, not the wrapper's owner -- confirmed live:
--    revoking it from authenticated made every caller fail with "permission denied for function
--    fn_is_confirmed_administrator_in_org" even though none of them call it directly. It answers
--    only a yes/no question about the caller's own status against a public organization_code, so
--    direct callability is not a new exposure (same shape as fn_is_confirmed_administrator()
--    itself, already granted to authenticated).
revoke all on function admin.fn_is_confirmed_administrator_in_org(bigint) from public;
grant execute on function admin.fn_is_confirmed_administrator_in_org(bigint) to authenticated;

-- ============================================================================
-- PART 2 -- Scope the admin-bypass arm of fn_effective_interface_privileges to Platform
-- Operations. This is the one function fn_has_any_interface_privilege AND
-- fn_has_interface_privilege_in_org both call internally, so this closes the READ-side leak
-- (fn_can_view_app_user, fn_can_view_role_interface_privilege's callers, etc.) everywhere at
-- once without editing those callers. The registry tables (application*, privilege,
-- role_interface_privilege) stay reachable because a confirmed administrator's own user_role
-- row is anchored to DRUTHION_PLATFORM (fn_user_holds_admin_role), so
-- fn_has_any_interface_privilege's internal per-own-organization loop still resolves through
-- this same arm for that one organization.
-- ============================================================================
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
    and admin.fn_user_holds_admin_role(p_user_id)
    and exists (
      select 1 from admin.organization o
      where o.organization_id = p_organization_id
        and o.organization_code = 'DRUTHION_PLATFORM'
        and o.parent_organization_id is null
        and o.status = true
    );
$function$;

-- ============================================================================
-- PART 3 -- The frontend read-side twin: fn_all_active_interfaces_as_grants() gains the same
-- organization scope fn_effective_interface_privileges just got. Signature changes (0 args ->
-- 1), so the old overload is dropped explicitly -- CREATE OR REPLACE with a different argument
-- list creates a second function rather than replacing the first, which would leave the
-- unscoped zero-arg RPC live and callable.
-- ============================================================================
drop function if exists admin.fn_all_active_interfaces_as_grants();

create function admin.fn_all_active_interfaces_as_grants(p_organization_id bigint)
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
    and admin.fn_is_confirmed_administrator_in_org(p_organization_id);
$function$;

revoke all on function admin.fn_all_active_interfaces_as_grants(bigint) from public;
grant execute on function admin.fn_all_active_interfaces_as_grants(bigint) to authenticated;

-- ============================================================================
-- PART 4 -- Direct (non-fn_effective_interface_privileges) admin bypasses. Each of these
-- predates 20260926120000 and independently short-circuits straight to
-- admin.fn_is_confirmed_administrator(), bypassing the interface-privilege system entirely.
-- ============================================================================

-- app_user + user_organization writes.
create or replace function admin.fn_can_manage_user_organization(p_organization_id bigint, p_privilege_code text)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    p_organization_id is not null
    and (
      admin.fn_is_confirmed_administrator_in_org(p_organization_id)
      or (
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['APP_USERS', 'ACCESS_CONTROL'], upper(p_privilege_code))
      )
    );
$function$;

-- Role creation. Global (organization_id IS NULL) templates remain Platform Root's own
-- registry to maintain, unconditionally -- only the organization-scoped branch is bound.
create or replace function admin.fn_can_create_role(p_organization_id bigint, p_application_id bigint)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    case
      when p_organization_id is null then admin.fn_is_confirmed_administrator()
      when admin.fn_is_confirmed_administrator_in_org(p_organization_id) then true
      else
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ROLES'], 'CREATE')
        and exists (select 1 from admin.application a where a.application_id = p_application_id and a.status = true)
        and exists (select 1 from admin.organization_application oa where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true)
    end;
$function$;

-- Role management (rename/update/delete an existing role). Same global-template carve-out.
create or replace function admin.fn_can_manage_role(p_role_id bigint, p_privilege_code text)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and (
            admin.fn_is_confirmed_administrator_in_org(r.organization_id)
            or admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLES'], upper(p_privilege_code))
          )
        )
      )
  );
$function$;

-- Role-interface-grant management (what a role can do). Same shape as fn_can_manage_role.
create or replace function admin.fn_can_manage_role_interface_privilege(p_role_id bigint, p_privilege_code text)
returns boolean
language sql
stable security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and r.status = true
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and (
            admin.fn_is_confirmed_administrator_in_org(r.organization_id)
            or admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], upper(p_privilege_code))
          )
        )
      )
  );
$function$;

-- ============================================================================
-- PART 5 -- The two RLS policies with their own direct, unscoped admin bypass in the policy
-- text itself (not behind a function this migration already fixed).
-- ============================================================================
drop policy if exists user_organization_select on admin.user_organization;
create policy user_organization_select on admin.user_organization for select to authenticated
using (
  (user_id = admin.fn_caller_user_id())
  or admin.fn_is_confirmed_administrator_in_org(organization_id)
  or (admin.fn_can_access_organization(organization_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['APP_USERS', 'USER_ROLES', 'ACCESS_CONTROL'], 'READ'))
);

drop policy if exists user_role_select on admin.user_role;
create policy user_role_select on admin.user_role for select to authenticated
using (
  (user_id = admin.fn_caller_user_id())
  or admin.fn_is_confirmed_administrator_in_org(organization_id)
  or (admin.fn_can_access_organization(organization_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS', 'ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'READ'))
);

drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
with check (
  admin.fn_is_valid_user_role_assignment(user_id, role_id, organization_id, application_id, module_id, interface_id)
  and (
    admin.fn_is_confirmed_administrator_in_org(organization_id)
    or (admin.fn_can_access_organization(organization_id) and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE'))
  )
  and (
    admin.fn_is_confirmed_administrator_in_org(organization_id)
    or not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
);

drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
using (
  admin.fn_is_confirmed_administrator_in_org(organization_id)
  or (
    admin.fn_can_access_organization(organization_id)
    and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
    and not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
)
with check (
  admin.fn_is_valid_user_role_assignment(user_id, role_id, organization_id, application_id, module_id, interface_id)
  and (
    admin.fn_is_confirmed_administrator_in_org(organization_id)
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
  admin.fn_is_confirmed_administrator_in_org(organization_id)
  or (
    admin.fn_can_access_organization(organization_id)
    and admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'DELETE')
    and not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
);

-- ============================================================================
-- PART 6 -- Sibling-order uniqueness. admin.organization.display_order already exists live
-- with no duplicate sibling-group values (checked in PART 0); this makes that a real
-- constraint instead of only a column comment's claim.
-- ============================================================================
create unique index if not exists uq_organization_root_display_order
  on admin.organization (display_order)
  where parent_organization_id is null;

create unique index if not exists uq_organization_child_display_order
  on admin.organization (parent_organization_id, display_order)
  where parent_organization_id is not null;

-- ============================================================================
-- PART 7 -- admin.fn_move_organization_sibling. Authorization is bound to the shared PARENT
-- organization (mirrors fn_can_create_organization's own "a child's authority comes from its
-- parent" pattern), not the org-agnostic fn_has_any_interface_privilege the never-applied
-- admin-schema original used -- that shape would let a caller with ORGANIZATIONS/UPDATE
-- in their own, unrelated organization reorder a completely different sibling group.
-- ============================================================================
create or replace function admin.fn_move_organization_sibling(
  p_organization_id bigint,
  p_direction text
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_parent_id bigint;
  v_current_order integer;
  v_neighbor_id bigint;
  v_neighbor_order integer;
  v_sentinel integer;
  v_authorized boolean;
begin
  if p_direction not in ('up', 'down') then
    raise exception 'Direction must be ''up'' or ''down''.';
  end if;

  select parent_organization_id, display_order into v_parent_id, v_current_order
  from admin.organization
  where organization_id = p_organization_id;

  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if v_parent_id is null then
    v_authorized := admin.fn_is_confirmed_administrator();
  else
    v_authorized :=
      admin.fn_can_access_organization(v_parent_id)
      and admin.fn_has_interface_privilege_in_org(v_parent_id, array['ORGANIZATIONS'], 'UPDATE');
  end if;

  if not v_authorized then
    raise exception 'You do not have permission to reorder organizations.';
  end if;

  if p_direction = 'up' then
    select organization_id, display_order into v_neighbor_id, v_neighbor_order
    from admin.organization
    where parent_organization_id is not distinct from v_parent_id
      and display_order < v_current_order
    order by display_order desc
    limit 1;
  else
    select organization_id, display_order into v_neighbor_id, v_neighbor_order
    from admin.organization
    where parent_organization_id is not distinct from v_parent_id
      and display_order > v_current_order
    order by display_order asc
    limit 1;
  end if;

  if v_neighbor_id is null then
    raise exception 'This organization is already % among its siblings.',
      (case when p_direction = 'up' then 'first' else 'last' end);
  end if;

  -- Three single-row updates, each leaving the table in a valid state on its own -- the only way
  -- to exchange two values under a plain (non-deferrable) partial unique index.
  v_sentinel := 2147483647 - (p_organization_id % 1000000);
  update admin.organization set display_order = v_sentinel where organization_id = p_organization_id;
  update admin.organization set display_order = v_current_order where organization_id = v_neighbor_id;
  update admin.organization set display_order = v_neighbor_order where organization_id = p_organization_id;

  return jsonb_build_object(
    'ok', true,
    'organization_id', p_organization_id,
    'swapped_with_organization_id', v_neighbor_id,
    'direction', p_direction
  );
end;
$$;

comment on function admin.fn_move_organization_sibling(bigint, text) is
  'Swaps display_order between an organization and its previous (''up'') or next (''down'') sibling under the same parent, atomically. Authorization is bound to the shared parent organization. The only supported way to reorder -- callers must never update display_order on two rows separately from the browser.';

revoke all on function admin.fn_move_organization_sibling(bigint, text) from public;
grant execute on function admin.fn_move_organization_sibling(bigint, text) to authenticated;

-- ============================================================================
-- PART 8 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_def text;
begin
  if to_regprocedure('admin.fn_all_active_interfaces_as_grants()') is not null then
    raise exception 'POST-CONDITION FAILED: the unscoped zero-arg fn_all_active_interfaces_as_grants() still exists.';
  end if;
  if to_regprocedure('admin.fn_all_active_interfaces_as_grants(bigint)') is null then
    raise exception 'POST-CONDITION FAILED: fn_all_active_interfaces_as_grants(bigint) was not created.';
  end if;
  if to_regprocedure('admin.fn_move_organization_sibling(bigint, text)') is null then
    raise exception 'POST-CONDITION FAILED: fn_move_organization_sibling(bigint, text) was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_move_organization_sibling(bigint, text)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_move_organization_sibling.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_is_confirmed_administrator_in_org(bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_is_confirmed_administrator_in_org, and every caller below invokes it as authenticated (nested SECURITY DEFINER calls from a SQL-language function are not permission-checked against the wrapper''s owner).';
  end if;

  select pg_get_functiondef(oid) into v_def from pg_proc where proname = 'fn_effective_interface_privileges' and pronamespace = 'admin'::regnamespace;
  if v_def !~ 'DRUTHION_PLATFORM' then
    raise exception 'POST-CONDITION FAILED: fn_effective_interface_privileges admin-bypass arm is not scoped to DRUTHION_PLATFORM.';
  end if;

  select qual || ' ' || coalesce(with_check, '') into v_def from pg_policies where schemaname = 'admin' and tablename = 'user_role' and policyname = 'user_role_insert';
  if v_def !~ 'fn_is_confirmed_administrator_in_org' or v_def ~ 'fn_is_confirmed_administrator\(\)' then
    raise exception 'POST-CONDITION FAILED: user_role_insert still has an unscoped administrator bypass.';
  end if;

  select qual || ' ' || coalesce(with_check, '') into v_def from pg_policies where schemaname = 'admin' and tablename = 'user_organization' and policyname = 'user_organization_select';
  if v_def !~ 'fn_is_confirmed_administrator_in_org' or v_def ~ 'fn_is_confirmed_administrator\(\)' then
    raise exception 'POST-CONDITION FAILED: user_organization_select still has an unscoped administrator bypass.';
  end if;

  if not exists (select 1 from pg_indexes where schemaname = 'admin' and tablename = 'organization' and indexname = 'uq_organization_root_display_order') then
    raise exception 'POST-CONDITION FAILED: uq_organization_root_display_order was not created.';
  end if;
  if not exists (select 1 from pg_indexes where schemaname = 'admin' and tablename = 'organization' and indexname = 'uq_organization_child_display_order') then
    raise exception 'POST-CONDITION FAILED: uq_organization_child_display_order was not created.';
  end if;

  raise notice 'Platform Root tenant-scope boundary applied. fn_move_organization_sibling created under admin.';
end $$;

commit;

notify pgrst, 'reload schema';

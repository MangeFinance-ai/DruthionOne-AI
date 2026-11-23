-- Druthion One -- let a parent organization's administrator READ (never write) app users and
-- memberships belonging to an authorized descendant, closing the gap that blocks Subtree(C) App
-- Users visibility for anyone who is not Platform Root.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Inspected live against ftvphmlllttgtpmmgzvp, not assumed from migration text.
--
-- admin.fn_can_view_app_user(p_target_user_id, p_target_primary_organization_id, p_interface_codes):
--   select admin.fn_has_interface_privilege_in_org(p_target_primary_organization_id, codes, 'READ')
--     or exists (select 1 from admin.user_role ur where ur.user_id = p_target_user_id ...
--                and admin.fn_has_interface_privilege_in_org(ur.organization_id, codes, 'READ'));
--
-- admin.user_organization's SELECT policy, third arm:
--   admin.fn_can_access_organization(organization_id)
--   and admin.fn_has_interface_privilege_in_org(organization_id, [...], 'READ')
--
-- Both authorize on admin.fn_has_interface_privilege_in_org(EXACT organization_id, ...) --
-- itself a per-organization check with no ancestor walk. A Druthion Operations administrator
-- holding APP_USERS/READ at Druthion Operations does NOT hold it "at APPLE INC" by that
-- function's own definition, so both checks return false for a descendant organization, and a
-- parent administrator cannot see a single user belonging to their own authorized subtree.
--
-- ⚠️ PLATFORM ROOT IS UNAFFECTED, WHICH IS WHY THIS WENT UNNOTICED. fn_has_interface_privilege_in_org
--    resolves through fn_effective_interface_privileges, whose arm 3 already grants a confirmed
--    administrator full CRUD on every active interface in any active organization -- so Root's
--    reads have never depended on the ancestor walk this migration adds. Every ordinary tenant
--    administrator has, until now.
--
-- ============================================================================
-- THE FIX, AND WHY IT DOES NOT CALL fn_authorized_organizations()
-- ============================================================================
-- fn_authorized_organizations()'s own ANCHOR TEST calls
-- admin.fn_has_interface_privilege_in_org(co.organization_id, ARRAY['ORGANIZATIONS'], 'READ').
-- If this migration made fn_has_interface_privilege_in_org (or anything it depends on) call
-- fn_authorized_organizations() back, that would be a genuine A-calls-B-calls-A cycle inside a
-- SECURITY DEFINER chain RLS itself depends on -- exactly what was flagged to avoid.
--
-- The fix is therefore a NEW, independent function, admin.fn_has_interface_privilege_in_org_or_ancestor,
-- that walks UP from the target organization using the exact recursive pattern
-- admin.fn_tenant_root_organization_id already uses (provider-bounded, visited-array cycle
-- guard, depth ceiling), and at each step calls the EXISTING, unmodified, non-recursive
-- admin.fn_has_interface_privilege_in_org(that level, ...). It does not touch
-- fn_has_interface_privilege_in_org itself -- that function is used far beyond app-user
-- visibility (fn_assign_access, fn_switch_application, several other RLS policies), and widening
-- it directly would silently grant subtree-level authority to every write path that calls it,
-- which is exactly the "parent visibility must not imply blanket child write rights" rule this
-- migration is scoped to respect.
--
-- ⚠️ ONLY THE TWO READ-SIDE CALLERS NAMED ABOVE ARE CHANGED: fn_can_view_app_user (app_user's
--    SELECT policy) and user_organization_select's third arm. Every WRITE policy, every CREATE
--    routine, fn_assign_access, fn_switch_application and fn_effective_interface_privileges
--    itself are untouched -- a parent seeing a descendant's user does not grant them CREATE,
--    UPDATE, DELETE or impersonation there.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260930100000_subtree_app_user_visibility_rollback.sql
--
-- ⚠️ NOT APPLIED. Written and reviewed only -- see the session report for why.

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint, text[], text)') is null then
    raise exception 'admin.fn_has_interface_privilege_in_org(bigint, text[], text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_view_app_user(bigint, bigint, text[])') is null then
    raise exception 'admin.fn_can_view_app_user(bigint, bigint, text[]) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_policy where polname = 'user_organization_select' and polrelid = 'admin.user_organization'::regclass) then
    raise exception 'admin.user_organization_select policy not found. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The ancestor-aware check. Read-only, and named to say exactly that: "in this
-- organization OR an ancestor of it", never a descendant, never a sibling.
-- ============================================================================
create or replace function admin.fn_has_interface_privilege_in_org_or_ancestor(
  p_organization_id bigint,
  p_interface_codes text[],
  p_privilege_code text default 'READ'
)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with recursive provider as (
    select admin.fn_provider_organization_id() as provider_id
  ),
  chain as (
    select o.organization_id, o.parent_organization_id, 1 as depth, array[o.organization_id] as visited
    from admin.organization o
    where o.organization_id = p_organization_id
    union all
    select parent.organization_id, parent.parent_organization_id, c.depth + 1, array_append(c.visited, parent.organization_id)
    from chain c
    join admin.organization parent on parent.organization_id = c.parent_organization_id
    cross join provider p
    where c.depth < 64
      and not (parent.organization_id = any (c.visited))
      -- The provider's own level is included (a Platform-Operations-level grant should count),
      -- but the walk stops climbing past it -- there is nothing above the provider to ask about.
      and (c.organization_id is distinct from p.provider_id)
  )
  select exists (
    select 1 from chain c
    where admin.fn_has_interface_privilege_in_org(c.organization_id, p_interface_codes, p_privilege_code)
  );
$function$;

revoke all on function admin.fn_has_interface_privilege_in_org_or_ancestor(bigint, text[], text) from public;
grant execute on function admin.fn_has_interface_privilege_in_org_or_ancestor(bigint, text[], text) to authenticated;

-- ============================================================================
-- PART 2 -- fn_can_view_app_user, using the ancestor-aware check in place of the exact-org one.
-- Same shape otherwise: an OR of "the target's own primary organization" and "any organization
-- the target holds an active role in".
-- ============================================================================
create or replace function admin.fn_can_view_app_user(p_target_user_id bigint, p_target_primary_organization_id bigint, p_interface_codes text[])
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select
    admin.fn_has_interface_privilege_in_org_or_ancestor(p_target_primary_organization_id, p_interface_codes, 'READ')
    or exists (
      select 1 from admin.user_role ur
      where ur.user_id = p_target_user_id and ur.status = true
        and admin.fn_has_interface_privilege_in_org_or_ancestor(ur.organization_id, p_interface_codes, 'READ')
    );
$function$;

revoke all on function admin.fn_can_view_app_user(bigint, bigint, text[]) from public;
grant execute on function admin.fn_can_view_app_user(bigint, bigint, text[]) to authenticated;

-- ============================================================================
-- PART 3 -- admin.user_organization's SELECT policy, third arm only. The first two arms (self,
-- confirmed administrator) are untouched.
-- ============================================================================
drop policy if exists user_organization_select on admin.user_organization;
create policy user_organization_select on admin.user_organization
  for select
  using (
    (user_id = admin.fn_caller_user_id())
    or admin.fn_is_confirmed_administrator_in_org(organization_id)
    or (
      admin.fn_can_access_organization(organization_id)
      and admin.fn_has_interface_privilege_in_org_or_ancestor(organization_id, array['APP_USERS', 'USER_ROLES', 'ACCESS_CONTROL'], 'READ')
    )
  );

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_has_interface_privilege_in_org_or_ancestor(bigint, text[], text)';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_has_interface_privilege_in_org_or_ancestor was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute the ancestor-aware check.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute the ancestor-aware check -- it must not.';
  end if;
  if not exists (select 1 from pg_policy where polname = 'user_organization_select' and polrelid = 'admin.user_organization'::regclass) then
    raise exception 'POST-CONDITION FAILED: user_organization_select policy is missing after the swap.';
  end if;
  raise notice 'App user and membership READ visibility now propagates from a parent organization to its authorized descendants. No write path was touched.';
end $$;

commit;

notify pgrst, 'reload schema';

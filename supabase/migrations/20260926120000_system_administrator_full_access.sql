-- Druthion One -- System Administrator automatic full-access bypass.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- admin.fn_is_confirmed_administrator() already exists and is already the AND-gate on every
-- write to the shared platform registry (application, application_module, application_interface,
-- role, privilege, role_interface_privilege). But it has never been wired into the thing that
-- actually decides what a signed-in user can DO: admin.fn_effective_interface_privileges(). A
-- confirmed administrator's access has always been whatever role_interface_privilege ROWS
-- happened to exist for their role -- a fixed snapshot, not automatic full access, and nothing
-- keeps it in sync when a new interface is registered later. This migration makes the two
-- actually agree: holding the literal global ADMIN role means automatic, dynamic, full access to
-- every currently-active interface, computed live, every time.
--
-- ============================================================================
-- TWO PRE-EXISTING BUGS THIS MIGRATION CLOSES AT THE SAME TIME
-- ============================================================================
-- Giving ADMIN this much power makes it worth closing, in the same migration, two ways an
-- ordinary user can grant themselves that role today -- both verified live against this project,
-- not assumed from a migration file:
--
--   1. admin.fn_assign_access(...) never checks fn_is_confirmed_administrator() or role_code. Its
--      only gates are "the target role is active" and "the caller holds ANY row (not even
--      filtered by privilege level -- READ is enough) on USER_ROLES / ACCESS_ASSIGNMENTS /
--      ACCESS_USER_ASSIGNMENTS in the target organization." Since ADMIN has no per-organization
--      restriction of its own, any user with ordinary read access to those interfaces in their
--      own organization can call this RPC to grant themselves (or anyone) the global ADMIN role.
--
--   2. That RPC is not the only door. src/features/app-users/services/membership.service.ts's
--      addMembership()/setMembershipStatus() write admin.user_role directly via PostgREST,
--      bypassing fn_assign_access entirely. The live user_role_insert/user_role_update RLS
--      policies check privilege only, never role_code -- so the direct-table path has the exact
--      same hole, closable only in RLS, since RLS is the actual authorization boundary there.
--
-- Both are fixed below. Self-service /signup is untouched -- it already assigns an
-- organization-scoped <ORGCODE>_ADMIN role, never the literal ADMIN role (see
-- 20260925100000_self_service_signup_and_onboarding.sql's own header), so it was never part of
-- either hole and is not touched by this migration.
--
-- ============================================================================
-- VERIFIED LIVE STATE THIS MIGRATION IS WRITTEN AGAINST
-- ============================================================================
-- This project's live schema/policy state does NOT match a straight read of the newest-dated
-- migration file for several of these objects -- several later migrations in this repo's history
-- were never applied to this specific project. Confirmed directly against the live database
-- (pg_proc, pg_policies) immediately before writing this file:
--   - admin.fn_role_assignable_in, admin.fn_role_grants_scope_ok, admin.fn_bootstrap_register_
--     administrator, admin.fn_auto_provision_admin_for_interface, admin.fn_platform_initialized
--     do NOT exist here.
--   - admin.fn_assign_access is the original (pre-org-scoping) body -- no fn_role_assignable_in
--     call, no access_change_audit insert.
--   - admin.user_role_insert / admin.user_role_update RLS policies carry NO organization_id
--     clause at all (simpler than the org-scoped version some migrations add elsewhere) --
--     just the interface-privilege check.
--   - admin.role_insert / _update / _delete carry no organization-scoping clause either, only
--     the interface-privilege + fn_is_confirmed_administrator() gate already documented above.
-- Do not "fix" this file to match a newer migration's assumed text; it is written to what this
-- project actually runs, verified moments before this file was authored.
--
-- Schema: admin (this project's live schema after the admin/mfin/wfo/app_audit split -- see
-- seeds/schema_admin_tables_creation.sql). Reversible:
--   supabase/rollbacks/20260926120000_system_administrator_full_access_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'admin.fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_interface_privileges(bigint, bigint)') is null then
    raise exception 'admin.fn_effective_interface_privileges(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_assign_access(bigint[], bigint[], bigint)') is null then
    raise exception 'admin.fn_assign_access(bigint[], bigint[], bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'admin.fn_caller_user_id() does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'role' and column_name = 'organization_id'
  ) then
    raise exception 'admin.role.organization_id does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'user_role' and policyname = 'user_role_insert') then
    raise exception 'admin.user_role_insert policy does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'user_role' and policyname = 'user_role_update') then
    raise exception 'admin.user_role_update policy does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The one place "does this user hold ADMIN" is decided, by user_id (not auth.uid()) --
-- needed because fn_effective_interface_privileges is called with an arbitrary p_user_id (a
-- target user, not always the caller -- e.g. impersonation, fn_can_view_app_user), so it cannot
-- reuse fn_is_confirmed_administrator() directly (that one is hardcoded to auth.uid()).
-- Not client-facing -- an internal building block only.
-- ============================================================================
create or replace function admin.fn_user_holds_admin_role(p_user_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select exists (
    select 1
    from admin.app_user au
    join admin.user_role ur on ur.user_id = au.user_id and ur.status = true
    join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN' and r.status = true
    where au.user_id = p_user_id and au.status = true
  );
$function$;

revoke all on function admin.fn_user_holds_admin_role(bigint) from public;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function admin.fn_user_holds_admin_role(bigint) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function admin.fn_user_holds_admin_role(bigint) from authenticated';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- fn_is_confirmed_administrator() now delegates to the function above, rather than
-- re-implementing the same join. Byte-identical external behavior (fn_caller_user_id() resolves
-- auth.uid() to a user_id exactly as the inlined query did; a caller with no app_user row still
-- correctly resolves to false), so every existing caller -- every RLS policy already gated on
-- this function, fn_save_role_grants, fn_create_role_and_assign, the frontend's
-- checkIsSystemAdministrator() RPC call -- needs no change at all.
-- ============================================================================
create or replace function admin.fn_is_confirmed_administrator()
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select admin.fn_user_holds_admin_role(admin.fn_caller_user_id());
$function$;

revoke all on function admin.fn_is_confirmed_administrator() from public;
grant execute on function admin.fn_is_confirmed_administrator() to authenticated;

-- ============================================================================
-- PART 3 -- The actual fix. admin.fn_effective_interface_privileges() gets a third arm: a
-- confirmed administrator's effective privileges are every active interface, full CRUD, computed
-- live from the registry -- independent of any stored role_interface_privilege row and
-- independent of p_organization_id (ADMIN is a global role by design; this is the same platform-
-- wide semantics fn_is_confirmed_administrator() itself already has, just finally connected to
-- what a user can actually DO). This single change is why no RLS policy text needs to change on
-- application / application_module / application_interface / role / privilege /
-- role_interface_privilege -- every one of their write policies is already
-- "fn_has_any_interface_privilege(...) AND fn_is_confirmed_administrator()", and
-- fn_has_any_interface_privilege() / fn_has_interface_privilege_in_org() both call this function
-- internally.
--
-- ⚠️ ponytail: the admin-bypass arm is a cross join over application_interface x 4 privilege
--    rows, re-evaluated on every call. Fine at this registry's scale (tens to low hundreds of
--    interfaces); revisit with a cached/materialized set only if application_interface grows
--    into the thousands or this shows up in slow-query logs.
-- ============================================================================
create or replace function admin.fn_effective_interface_privileges(p_user_id bigint, p_organization_id bigint)
returns table(interface_id bigint, privilege_id bigint)
language sql
stable
security definer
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

revoke all on function admin.fn_effective_interface_privileges(bigint, bigint) from public;
grant execute on function admin.fn_effective_interface_privileges(bigint, bigint) to authenticated;

-- ============================================================================
-- PART 4 -- New frontend-facing RPC: the ADMIN role's grants as a plain rowset, in the same
-- (interface_id, privilege_id) shape the frontend already builds from role_interface_privilege
-- for every other role. Zero arguments -- reads auth.uid() transitively via
-- fn_is_confirmed_administrator(), so a non-administrator caller gets zero rows back (fails
-- safe), never an error, even if a call site forgets to gate on isSystemAdministrator first.
-- ============================================================================
create or replace function admin.fn_all_active_interfaces_as_grants()
returns table(interface_id bigint, privilege_id bigint)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select ai.interface_id, cp.privilege_id
  from admin.application_interface ai
  cross join admin.privilege cp
  where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    and ai.status = true
    and admin.fn_is_confirmed_administrator();
$function$;

revoke all on function admin.fn_all_active_interfaces_as_grants() from public;
grant execute on function admin.fn_all_active_interfaces_as_grants() to authenticated;

-- ============================================================================
-- PART 5 -- Close bug #1: admin.fn_assign_access() gets one guard, inserted immediately after
-- its existing "role is unknown or inactive" check and before any id validation or write, so a
-- refusal changes nothing. Everything else in the body is byte-identical to the live version
-- (verified via pg_get_functiondef moments before writing this file) -- no org-scoping logic,
-- no access_change_audit insert exist in this project to preserve or interact with.
-- ============================================================================
create or replace function admin.fn_assign_access(p_user_ids bigint[], p_organization_ids bigint[], p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_id bigint;
  v_interface_ids bigint[];
  v_created_total int := 0;
  v_row_count int;
  v_user_id bigint;
  v_org_id bigint;
  v_invalid_user_ids bigint[];
  v_invalid_org_ids bigint[];
  v_total_candidates int;
begin
  if p_user_ids is null or array_length(p_user_ids, 1) is null then
    raise exception 'At least one app user is required.';
  end if;
  if p_organization_ids is null or array_length(p_organization_ids, 1) is null then
    raise exception 'At least one organization is required.';
  end if;
  if p_role_id is null then
    raise exception 'A role is required.';
  end if;

  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not exists (select 1 from admin.role where role_id = p_role_id and status = true) then
    raise exception 'Role % is unknown or inactive.', p_role_id;
  end if;

  -- ⚠️ THE FIX. Before any validation or write, so a refusal changes nothing. Closes the live,
  --    exploitable escalation this migration's header documents: without this, any caller
  --    holding ordinary read access to USER_ROLES/ACCESS_ASSIGNMENTS/ACCESS_USER_ASSIGNMENTS in
  --    their own organization could grant themselves (or anyone) the global ADMIN role.
  if exists (select 1 from admin.role r where r.role_id = p_role_id and r.role_code = 'ADMIN')
     and not admin.fn_user_holds_admin_role(v_caller_id) then
    raise exception 'Only a confirmed System Administrator may assign the ADMIN role.'
      using detail = jsonb_build_object('role_id', p_role_id, 'caller_user_id', v_caller_id)::text;
  end if;

  select array_agg(o) into v_invalid_org_ids
  from unnest(p_organization_ids) as o
  where not exists (select 1 from admin.organization where organization_id = o and status = true);

  select array_agg(u) into v_invalid_user_ids
  from unnest(p_user_ids) as u
  where not exists (select 1 from admin.app_user where user_id = u and status = true);

  if v_invalid_org_ids is not null or v_invalid_user_ids is not null then
    raise exception 'One or more requested users or organizations are invalid or inactive.'
      using detail = jsonb_build_object(
        'rejected_user_ids', coalesce(v_invalid_user_ids, array[]::bigint[]),
        'rejected_organization_ids', coalesce(v_invalid_org_ids, array[]::bigint[])
      )::text;
  end if;

  foreach v_org_id in array p_organization_ids loop
    if not exists (
      select 1
      from admin.user_role ur
      join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
      join admin.application_interface ai on ai.interface_id = fp.interface_id
      where ur.user_id = v_caller_id and ur.organization_id = v_org_id and ur.status = true
        and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
    ) then
      raise exception 'You do not have permission to assign access in organization %.', v_org_id
        using detail = jsonb_build_object('unauthorized_organization_id', v_org_id)::text;
    end if;
  end loop;

  select array_agg(distinct interface_id) into v_interface_ids
  from admin.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';
  if v_interface_ids is null or array_length(v_interface_ids, 1) is null then
    raise exception 'This role has no active interface grants to assign.';
  end if;

  foreach v_user_id in array p_user_ids loop
    foreach v_org_id in array p_organization_ids loop
      insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
      select v_user_id, p_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
      from admin.application_interface ai
      where ai.interface_id = any(v_interface_ids)
        and ai.status = true
        and not exists (
          select 1 from admin.user_role ur2
          where ur2.user_id = v_user_id and ur2.organization_id = v_org_id
            and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id
        );
      get diagnostics v_row_count = row_count;
      v_created_total := v_created_total + v_row_count;
    end loop;
  end loop;

  select count(*) into v_total_candidates
  from admin.application_interface ai
  where ai.interface_id = any(v_interface_ids) and ai.status = true;
  v_total_candidates := v_total_candidates * array_length(p_user_ids, 1) * array_length(p_organization_ids, 1);

  return jsonb_build_object(
    'role_id', p_role_id,
    'users_processed', array_length(p_user_ids, 1),
    'organizations_processed', array_length(p_organization_ids, 1),
    'rows_created', v_created_total,
    'rows_skipped_existing', greatest(v_total_candidates - v_created_total, 0)
  );
end;
$function$;

revoke all on function admin.fn_assign_access(bigint[], bigint[], bigint) from public;
grant execute on function admin.fn_assign_access(bigint[], bigint[], bigint) to authenticated;

-- ============================================================================
-- PART 6 -- Close bug #2: the direct-table path. admin.user_role's INSERT/UPDATE policies gain
-- the same guard as fn_assign_access above -- RLS is the only boundary this path (addMembership/
-- setMembershipStatus writing admin.user_role directly via PostgREST) actually answers to.
--
-- ⚠️ `user_role.role_id` IS QUALIFIED EXPLICITLY. The subquery's own range table (admin.role r)
--    would otherwise let a bare `role_id` resolve to `r.role_id`, turning the predicate into the
--    tautology `r.role_id = r.role_id` -- silent, and it would defeat this entire policy change.
--
-- user_role_delete and user_role_select are untouched -- removing or reading access is not an
-- escalation vector. Preserving the live text exactly otherwise (verified via pg_policies moments
-- before writing this file): no organization_id clause exists on these two policies in this
-- project today, so none is added here either.
-- ============================================================================
drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE')
  and (
    admin.fn_is_confirmed_administrator()
    or not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
);

drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
using (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
  and (
    admin.fn_is_confirmed_administrator()
    or not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
)
with check (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
  and (
    admin.fn_is_confirmed_administrator()
    or not exists (select 1 from admin.role r where r.role_id = user_role.role_id and r.role_code = 'ADMIN')
  )
);

-- ============================================================================
-- PART 7 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_def text;
begin
  if (select prosecdef from pg_proc where oid = 'admin.fn_is_confirmed_administrator()'::regprocedure) is not true then
    raise exception 'POST-CONDITION FAILED: fn_is_confirmed_administrator is not SECURITY DEFINER.';
  end if;
  if (select prosecdef from pg_proc where oid = 'admin.fn_effective_interface_privileges(bigint,bigint)'::regprocedure) is not true then
    raise exception 'POST-CONDITION FAILED: fn_effective_interface_privileges is not SECURITY DEFINER.';
  end if;
  if (select prosecdef from pg_proc where oid = 'admin.fn_assign_access(bigint[],bigint[],bigint)'::regprocedure) is not true then
    raise exception 'POST-CONDITION FAILED: fn_assign_access is not SECURITY DEFINER.';
  end if;

  if not has_function_privilege('authenticated', 'admin.fn_is_confirmed_administrator()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_is_confirmed_administrator.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_effective_interface_privileges.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_assign_access(bigint[],bigint[],bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_assign_access.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_all_active_interfaces_as_grants()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_all_active_interfaces_as_grants.';
  end if;

  if has_function_privilege('authenticated', 'admin.fn_user_holds_admin_role(bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated can execute fn_user_holds_admin_role, which must stay internal-only.';
  end if;
  if has_function_privilege('anon', 'admin.fn_user_holds_admin_role(bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_user_holds_admin_role, which must stay internal-only.';
  end if;

  select pg_get_functiondef('admin.fn_assign_access(bigint[],bigint[],bigint)'::regprocedure) into v_def;
  if v_def !~ 'Only a confirmed System Administrator may assign the ADMIN role' then
    raise exception 'POST-CONDITION FAILED: fn_assign_access is missing the ADMIN-assignment guard.';
  end if;

  select qual || ' ' || coalesce(with_check, '') into v_def
  from pg_policies where schemaname = 'admin' and tablename = 'user_role' and policyname = 'user_role_insert';
  if v_def !~ 'role_code' then
    raise exception 'POST-CONDITION FAILED: user_role_insert is missing the ADMIN-assignment guard.';
  end if;

  select qual || ' ' || coalesce(with_check, '') into v_def
  from pg_policies where schemaname = 'admin' and tablename = 'user_role' and policyname = 'user_role_update';
  if v_def !~ 'role_code' then
    raise exception 'POST-CONDITION FAILED: user_role_update is missing the ADMIN-assignment guard.';
  end if;

  raise notice 'System Administrator full-access bypass installed and verified.';
end $$;

commit;

notify pgrst, 'reload schema';

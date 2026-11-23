-- Druthion One -- organization-scope the two role-grant RPCs.
--
-- ============================================================================
-- THE DEFECT, DEMONSTRATED BEFORE IT WAS FIXED
-- ============================================================================
-- `fn_save_role_grants` and `fn_sync_role_holders` take a `p_role_id` and never
-- ask which organization owns it. Both authority checks are organization-blind:
--
--   fn_is_confirmed_administrator()   names no organization at all -- ADMIN
--                                     anywhere is true
--   fn_has_any_interface_privilege()  explicitly ORs across every organization
--                                     the caller holds
--
-- Neither is tied to the owner of `p_role_id`. Reproduced end to end in
-- supabase/audits/role_scope_cross_tenant_proof.sql, with both function bodies
-- copied verbatim: Alice, a confirmed ADMIN in organization 1 holding UPDATE on
-- ROLE_INTERFACES there and with ZERO rows in organization 2, passed
-- organization 2's own role id and
--
--   * GRANTED an organization 2 user access to a new interface, then
--   * STRIPPED that user of every access row they had.
--
-- Cross-tenant privilege escalation, and cross-tenant denial of service.
--
-- ⚠️ THE CHECK ALREADY EXISTED AND WAS SIMPLY NOT CONSULTED. In that run,
--    `fn_role_assignable_in(20, 1)` returned FALSE the whole time. 20260910120000
--    added that helper and bolted it onto `fn_assign_access`, and its own header
--    says why these two needed the same treatment:
--
--      "A policy cannot do this: fn_assign_access is SECURITY DEFINER, so RLS
--       does not apply inside it. The check has to be written explicitly ...
--       Without it, an organization-scoped role stays assignable anywhere and
--       the column is decoration."
--
--    `role_update` in that migration DOES enforce the scope. It is inert here
--    for exactly the stated reason: these functions are SECURITY DEFINER, so
--    RLS never runs inside them.
--
-- ============================================================================
-- ⚠️ WHAT IS *NOT* A DEFECT, AND IS DELIBERATELY PRESERVED
-- ============================================================================
-- A GLOBAL role (`role.organization_id is null`) reaching every organization is
-- the CURRENT DOMAIN CONTRACT, stated by the product itself. The registration
-- row for the interface that governs this, in 20260906150000:
--
--   ('ACCESS_ROLE_PERMISSIONS', 'Role Permissions',
--    'Configure what a role grants -- affects every user currently assigned
--     that role, in every organization.')
--
-- and 20260910120000: "This does NOT retroactively split existing shared roles.
-- Every current role becomes global (organization_id null), which is exactly
-- today's behaviour." ADMIN itself is a global role.
--
-- So the cross-organization sweep on a GLOBAL role is intended, is what the
-- screen says it does, and is left exactly as it is. Narrowing it would be
-- inventing semantics and would break the platform-configuration roles the
-- product depends on.
--
-- The defect is ONLY this: an ORGANIZATION-OWNED role, the shape 20260910120000
-- introduced, is editable from a different organization.
--
-- ============================================================================
-- WHAT THIS MIGRATION DOES
-- ============================================================================
-- 1. Adds `fn_role_grants_scope_ok(p_role_id)` -- scope, and nothing else. The
--    existing authority gates stay where they are, untouched, so the two
--    concerns stay separately reviewable.
-- 2. Re-declares both functions with that check inserted. Everything else in
--    both bodies is byte-identical to 20260906150000 -- the same technique
--    20260910120000 used on fn_assign_access, and for the same reason: a
--    same-signature function cannot be wrapped.
--
-- ⚠️ THE CHECK IS ENFORCED IN BOTH, INDEPENDENTLY, NOT ONLY IN THE CALLER.
--    `fn_sync_role_holders` carries `grant execute ... to authenticated` and is
--    therefore a client-reachable RPC in its own right. 20260906150000's comment
--    -- "its own authority check is intentionally the plain per-interface
--    privilege check (the confirmed-Administrator gate is enforced once, by the
--    caller)" -- describes the INTERNAL call path and is true of it, but a
--    directly-invoked function gets no caller to enforce anything. Relying on
--    fn_save_role_grants to gate it is precisely how the escalation above
--    reached user_role. So it checks for itself.
--
-- ⚠️ IT DOES NOT REVOKE EXECUTE FROM ANYONE. Revoking would break the Role
--    Permissions screen for legitimate administrators while leaving the hole
--    open for anything reaching the RPC another way. The grants are re-stated
--    below exactly as 20260906150000 left them.
--
-- ⚠️ IT DOES NOT EDIT 20260910120000 OR ANY OTHER APPLIED MIGRATION.
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260913185000_fix_role_scope_authorization_rollback.sql
--
-- NOT APPLIED to any live project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- Preflight. Everything this migration depends on, checked.
-- ============================================================================
do $$
declare v_missing text[] := array[]::text[];
begin
  -- The column the whole fix is about. Without it there is no scope to enforce
  -- and this migration would be adding a check that is always true.
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'role' and column_name = 'organization_id'
  ) then
    raise exception
      'admin.role has no organization_id column. 20260910120000_role_organization_scope has not been applied, '
      'so there are no organization-owned roles to scope and this migration has nothing to enforce. Nothing was changed.';
  end if;

  -- The helpers the new predicate and the restated bodies call.
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint, text[], text)') is null then
    v_missing := v_missing || 'fn_has_interface_privilege_in_org(bigint, text[], text)';
  end if;
  if to_regprocedure('admin.fn_effective_interface_privileges(bigint, bigint)') is null then
    v_missing := v_missing || 'fn_effective_interface_privileges(bigint, bigint)';
  end if;
  if to_regprocedure('admin.fn_has_any_interface_privilege(text[], text)') is null then
    v_missing := v_missing || 'fn_has_any_interface_privilege(text[], text)';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    v_missing := v_missing || 'fn_is_confirmed_administrator()';
  end if;

  -- ⚠️ The two targets must ALREADY EXIST with these exact signatures. If they
  --    do not, `create or replace` below would CREATE them rather than replace
  --    them -- silently installing a second overload beside a still-vulnerable
  --    original, which is worse than not running at all.
  if to_regprocedure('admin.fn_save_role_grants(bigint, jsonb, bigint[])') is null then
    v_missing := v_missing || 'fn_save_role_grants(bigint, jsonb, bigint[])';
  end if;
  if to_regprocedure('admin.fn_sync_role_holders(bigint)') is null then
    v_missing := v_missing || 'fn_sync_role_holders(bigint)';
  end if;

  if array_length(v_missing, 1) > 0 then
    raise exception
      'These functions are missing from admin: %. This migration replaces two of them and calls the rest; '
      'running it against a schema that does not have them would install overloads rather than fixes. Nothing was changed.',
      array_to_string(v_missing, ', ');
  end if;

  raise notice 'Preflight passed: role.organization_id present, both target functions present with the expected signatures.';
end $$;

-- Report the exposure this migration closes, from real data, before closing it.
do $$
declare v_owned int; v_global int;
begin
  select count(*) filter (where organization_id is not null),
         count(*) filter (where organization_id is null)
    into v_owned, v_global
  from admin.role;
  raise notice '--- roles: % organization-owned (newly protected), % global (behaviour unchanged) ---', v_owned, v_global;
end $$;

-- ============================================================================
-- PART 2 -- The scope predicate. Scope only -- authority stays in the callers.
--
-- ⚠️ WHY NOT `fn_role_assignable_in(p_role_id, fn_caller_organization_id())`.
--    That is the obvious reuse and it is WEAKER than it looks.
--    `fn_caller_organization_id()` returns `app_user.organization_id` -- the
--    caller's single HOME organization -- while a user may hold user_role rows
--    in several. So that spelling authorizes by where the caller LIVES rather
--    than by where they hold the privilege, and a caller homed in organization B
--    whose only ROLE_INTERFACES grant is in organization A would still pass.
--
--    Asking `fn_has_interface_privilege_in_org(<owning org>, ...)` instead ties
--    the decision to the privilege actually held IN THE OWNING ORGANIZATION,
--    which is what "authorized against the organization that owns p_role_id"
--    means. fn_assign_access's use of fn_role_assignable_in stays as it is --
--    it is checking a different question (may this role be assigned in this
--    target organization) and it already loops per organization.
-- ============================================================================
create or replace function admin.fn_role_grants_scope_ok(p_role_id bigint)
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and (
        -- GLOBAL role: unchanged. Platform configuration, reaches every
        -- organization by design -- see the header. The caller's authority is
        -- still checked by the gate in each calling function; this predicate
        -- simply does not narrow it.
        r.organization_id is null
        or
        -- ORGANIZATION-OWNED role: the caller must hold the role-permission
        -- privilege IN THE ORGANIZATION THAT OWNS IT. This is the check whose
        -- absence produced the escalation.
        admin.fn_has_interface_privilege_in_org(
          r.organization_id,
          array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'],
          'UPDATE')
      )
  );
$$;

comment on function admin.fn_role_grants_scope_ok(bigint) is
  'True when the caller may change the Application Grants of this role: always for a global role (platform configuration, per ACCESS_ROLE_PERMISSIONS'' own contract), and for an organization-owned role only when the caller holds ROLE_INTERFACES/ACCESS_ROLE_PERMISSIONS UPDATE in the owning organization. Scope only -- authority is checked separately by each caller. Called inside SECURITY DEFINER functions, where RLS does not apply.';

-- ⚠️ NOT granted to authenticated. Its only callers are the two SECURITY
--    DEFINER functions below, and a nested call inside a definer function runs
--    with the definer's rights -- the caller needs no EXECUTE of its own. The
--    `anon`/`authenticated` revokes are explicit because this schema's
--    out-of-repo default ACL grants routine EXECUTE to both, so a new function
--    is born reachable; `revoke ... from public` alone would not remove that.
revoke all on function admin.fn_role_grants_scope_ok(bigint) from public;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'revoke all on function admin.fn_role_grants_scope_ok(bigint) from anon';
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'revoke all on function admin.fn_role_grants_scope_ok(bigint) from authenticated';
  end if;
end $$;

-- ============================================================================
-- PART 3 -- fn_sync_role_holders, with the scope check.
--
-- Everything below is byte-identical to 20260906150000's definition except the
-- single `if not admin.fn_role_grants_scope_ok(...)` block, which is
-- placed AFTER the existing authority check and BEFORE the first statement that
-- reads or writes anything for p_role_id. A refusal therefore raises before any
-- row is touched.
-- ============================================================================
create or replace function admin.fn_sync_role_holders(p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_interface_ids bigint[];
  v_added int := 0;
  v_removed int := 0;
  v_row_count int;
  v_users_affected int;
  v_orgs_affected int;
  v_holder record;
begin
  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where ur.user_id = v_caller_id and ur.status = true
      and ai.interface_code in ('ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS')
      and pr.privilege_code = 'UPDATE'
  ) then
    raise exception 'You do not have permission to synchronize this role''s holders.';
  end if;

  -- ⚠️ THE FIX. Enforced here independently of fn_save_role_grants, because
  --    this function is granted to `authenticated` and is therefore directly
  --    callable -- a direct caller has no caller above it to gate anything.
  if not admin.fn_role_grants_scope_ok(p_role_id) then
    raise exception 'This role belongs to an organization you do not administer, so its holders cannot be synchronized from here.'
      using detail = jsonb_build_object('role_id', p_role_id)::text;
  end if;

  select count(distinct user_id), count(distinct organization_id) into v_users_affected, v_orgs_affected
  from admin.user_role where role_id = p_role_id;

  select array_agg(distinct interface_id) into v_interface_ids
  from admin.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';

  for v_holder in
    select distinct user_id, organization_id from admin.user_role where role_id = p_role_id
  loop
    insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select v_holder.user_id, p_role_id, v_holder.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
    from admin.application_interface ai
    where ai.interface_id = any(coalesce(v_interface_ids, array[]::bigint[]))
      and ai.status = true
      and not exists (
        select 1 from admin.user_role ur2
        where ur2.user_id = v_holder.user_id and ur2.organization_id = v_holder.organization_id
          and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id
      );
    get diagnostics v_row_count = row_count;
    v_added := v_added + v_row_count;
  end loop;

  delete from admin.user_role
  where role_id = p_role_id
    and interface_id <> all(coalesce(v_interface_ids, array[]::bigint[]));
  get diagnostics v_row_count = row_count;
  v_removed := v_row_count;

  return jsonb_build_object(
    'role_id', p_role_id,
    'rows_added', v_added,
    'rows_removed', v_removed,
    'users_affected', coalesce(v_users_affected, 0),
    'organizations_affected', coalesce(v_orgs_affected, 0)
  );
end;
$$;

revoke all on function admin.fn_sync_role_holders(bigint) from public;
grant execute on function admin.fn_sync_role_holders(bigint) to authenticated;

-- ============================================================================
-- PART 4 -- fn_save_role_grants, with the scope check.
--
-- Byte-identical to 20260906150000 except the same single block, placed after
-- the existing authority gate and before the DELETE -- so a refusal raises with
-- zero role_interface_privilege rows touched.
-- ============================================================================
create or replace function admin.fn_save_role_grants(
  p_role_id bigint,
  p_insert jsonb,
  p_delete_ids bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_added int := 0;
  v_removed int := 0;
  v_sync jsonb;
begin
  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not (
    admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'UPDATE')
    and admin.fn_is_confirmed_administrator()
  ) then
    raise exception 'You do not have permission to change this role''s Application Grants.';
  end if;

  -- ⚠️ THE FIX. Before the first write, so a refusal changes nothing.
  if not admin.fn_role_grants_scope_ok(p_role_id) then
    raise exception 'This role belongs to an organization you do not administer, so its Application Grants cannot be changed from here.'
      using detail = jsonb_build_object('role_id', p_role_id)::text;
  end if;

  if p_delete_ids is not null and array_length(p_delete_ids, 1) is not null then
    delete from admin.role_interface_privilege
    where role_interface_privilege_id = any(p_delete_ids) and role_id = p_role_id;
    get diagnostics v_removed = row_count;
  end if;

  if p_insert is not null and jsonb_typeof(p_insert) = 'array' and jsonb_array_length(p_insert) > 0 then
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select p_role_id, (elem->>'interface_id')::bigint, (elem->>'privilege_id')::bigint, 'ALLOW', true
    from jsonb_array_elements(p_insert) as elem;
    get diagnostics v_added = row_count;
  end if;

  -- Same transaction: the holder-sync below sees the grant changes just made above.
  v_sync := admin.fn_sync_role_holders(p_role_id);

  return v_sync || jsonb_build_object('grants_added', v_added, 'grants_removed', v_removed);
end;
$$;

revoke all on function admin.fn_save_role_grants(bigint, jsonb, bigint[]) from public;
grant execute on function admin.fn_save_role_grants(bigint, jsonb, bigint[]) to authenticated;

-- ============================================================================
-- PART 5 -- Closing assertions. Inside the transaction, so a violation rolls
--           the whole thing back.
-- ============================================================================
do $$
declare r record; v_detail text;
begin
  -- ⚠️ SECURITY DEFINER and the pinned search_path must have survived the
  --    re-declaration. `create or replace function` does NOT inherit either --
  --    both are properties of the new definition, and omitting `set search_path`
  --    on a definer function is the classic search-path hijack. Asserted rather
  --    than trusted to the eye.
  for r in
    select p.proname, p.prosecdef, coalesce(array_to_string(p.proconfig, ','), '') as cfg
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin'
      and p.proname in ('fn_save_role_grants', 'fn_sync_role_holders', 'fn_role_grants_scope_ok')
  loop
    if not r.prosecdef then
      raise exception 'FAIL: %() is no longer SECURITY DEFINER.', r.proname;
    end if;
    if r.cfg not like '%search_path=admin, pg_temp%' then
      raise exception 'FAIL: %() lost its pinned search_path (proconfig is %).', r.proname, coalesce(r.cfg, '<null>');
    end if;
  end loop;
  raise notice 'All three functions are SECURITY DEFINER with search_path pinned to admin, pg_temp.';

  -- Exactly one overload of each. A stray second signature would mean the
  -- preflight was bypassed and the vulnerable original is still reachable.
  select string_agg(proname || ' x' || cnt, ', ') into v_detail from (
    select p.proname, count(*) as cnt
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname in ('fn_save_role_grants', 'fn_sync_role_holders')
    group by p.proname having count(*) <> 1
  ) s;
  if v_detail is not null then
    raise exception 'FAIL: more than one overload exists for: %. The vulnerable definition may still be callable.', v_detail;
  end if;

  -- The client grants are exactly what 20260906150000 left. This migration is
  -- not allowed to have solved the problem by taking EXECUTE away.
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    if not has_function_privilege('authenticated', 'admin.fn_save_role_grants(bigint, jsonb, bigint[])', 'EXECUTE') then
      raise exception 'FAIL: authenticated lost EXECUTE on fn_save_role_grants. This fix must not be a revoke.';
    end if;
    if not has_function_privilege('authenticated', 'admin.fn_sync_role_holders(bigint)', 'EXECUTE') then
      raise exception 'FAIL: authenticated lost EXECUTE on fn_sync_role_holders. This fix must not be a revoke.';
    end if;
  end if;
  raise notice 'Role Permissions remains callable by authenticated -- the fix is in the body, not the ACL.';

  -- And the scope check is actually present in both bodies.
  select string_agg(p.proname, ', ') into v_detail
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin'
    and p.proname in ('fn_save_role_grants', 'fn_sync_role_holders')
    and pg_get_functiondef(p.oid) not like '%fn_role_grants_scope_ok%';
  if v_detail is not null then
    raise exception 'FAIL: these functions do not call fn_role_grants_scope_ok: %.', v_detail;
  end if;
  raise notice 'Both functions call fn_role_grants_scope_ok independently.';

  -- This migration changes no policy and no other function.
  raise notice 'Policies in admin: % (this migration creates and drops none).',
    (select count(*) from pg_policies where schemaname = 'admin');
end $$;

do $$
begin
  raise notice '';
  raise notice '--- Role-grant scope enforced ---';
  raise notice 'Organization-owned roles now require ROLE_INTERFACES/ACCESS_ROLE_PERMISSIONS UPDATE in the OWNING organization.';
  raise notice 'Global roles are unchanged: platform configuration, reaching every organization, exactly as ACCESS_ROLE_PERMISSIONS describes itself.';
  raise notice '';
  raise notice '⚠️ STILL OPEN, and out of scope for this migration: fn_sync_role_holders does NOT require';
  raise notice '   fn_is_confirmed_administrator() -- 20260906150000 omitted it deliberately because the';
  raise notice '   function was written as an internal helper. A non-administrator holding ROLE_INTERFACES';
  raise notice '   UPDATE can still call it directly on a GLOBAL role. That is a separate product decision';
  raise notice '   about the admin gate, not a tenancy defect, and inventing it here would be new semantics.';
end $$;

commit;

notify pgrst, 'reload schema';

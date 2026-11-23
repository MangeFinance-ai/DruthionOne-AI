-- Rollback for 20260913185000_fix_role_scope_authorization.sql
--
-- ============================================================================
-- ⚠️ THIS ROLLBACK RESTORES A PROVEN CROSS-TENANT PRIVILEGE ESCALATION.
-- ============================================================================
-- It puts `fn_save_role_grants` and `fn_sync_role_holders` back to their
-- 20260906150000 definitions, which is by construction the vulnerable pair. It
-- exists because every migration in this repository has a counterpart and
-- because an emergency needs a way back, NOT because running it is ever a
-- routine choice.
--
-- After this runs, an administrator of one organization can once again grant and
-- revoke another organization's users' access by passing that organization's
-- role id -- reproducible with supabase/audits/role_scope_cross_tenant_proof.sql.
--
-- If the problem is a legitimate same-organization administrator being refused,
-- that is a bug in the predicate, and the fix is a forward migration that
-- corrects `fn_role_grants_scope_ok` -- not this file.
--
-- ⚠️ IT RESTORES THE BODIES VERBATIM FROM 20260906150000 and changes nothing
--    else. It does not touch 20260910120000's fn_assign_access, fn_role_assignable_in,
--    any policy, or any grant beyond re-stating the two the forward migration
--    re-stated.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'RESTORING THE PRE-20260913185000 ROLE-GRANT FUNCTIONS.';
  raise warning 'Organization-owned roles become editable from ANY organization';
  raise warning 'whose administrator holds ROLE_INTERFACES/ACCESS_ROLE_PERMISSIONS';
  raise warning 'UPDATE anywhere. This is a known, demonstrated escalation.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- fn_sync_role_holders, exactly as 20260906150000 defined it.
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
-- PART 2 -- fn_save_role_grants, exactly as 20260906150000 defined it.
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
-- PART 3 -- Drop the predicate, now that nothing references it.
-- ============================================================================
drop function if exists admin.fn_role_grants_scope_ok(bigint);

-- ⚠️ NOT dropped: fn_role_assignable_in, fn_has_interface_privilege_in_org,
--    fn_effective_interface_privileges and every other helper. They belong to
--    earlier migrations and fn_assign_access and the policies still call them.

-- ============================================================================
-- PART 4 -- Prove what this file must NOT have done.
-- ============================================================================
do $$
declare r record; v_count int;
begin
  for r in
    select p.proname, p.prosecdef, coalesce(array_to_string(p.proconfig, ','), '') as cfg
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname in ('fn_save_role_grants', 'fn_sync_role_holders')
  loop
    if not r.prosecdef then
      raise exception 'FAIL: %() is no longer SECURITY DEFINER.', r.proname;
    end if;
    if r.cfg not like '%search_path=admin, pg_temp%' then
      raise exception 'FAIL: %() lost its pinned search_path.', r.proname;
    end if;
  end loop;

  if to_regprocedure('admin.fn_role_assignable_in(bigint, bigint)') is null then
    raise exception 'FAIL: fn_role_assignable_in was dropped. It belongs to 20260910120000 and fn_assign_access calls it.';
  end if;
  if to_regprocedure('admin.fn_assign_access(bigint[], bigint[], bigint)') is null then
    raise exception 'FAIL: fn_assign_access is missing.';
  end if;

  select count(*) into v_count from pg_policies where schemaname = 'admin';
  raise notice 'Policies in admin: % (this rollback creates and drops none).', v_count;
  raise notice 'Rolled back. The cross-tenant escalation is REACHABLE AGAIN.';
end $$;

commit;

notify pgrst, 'reload schema';

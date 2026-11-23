-- Druthion One -- organization scope for roles (item 6).
--
-- THE PROBLEM, RESTATED PRECISELY
-- role_interface_privilege is not organization-scoped: a role's grants are global. So the same
-- role reused in two organizations shares one set of permissions, and editing it in one
-- organization silently changes the other. Removing the organization dropdown from the Role
-- Permissions UI does not change that -- it only hides the fact.
--
-- WHY THIS SCOPES `role` AND NOT `role_interface_privilege`
-- Adding organization_id to role_interface_privilege is the option ROADMAP.md already records,
-- and it is the expensive one: that table is the largest grant table in the schema, every read
-- path joins it, and every existing row needs a tenant assigned. It also permits a shape nobody
-- has asked for -- one role meaning different things in different organizations, which is
-- exactly the confusion this change exists to remove.
--
-- Scoping the ROLE instead gets the isolation with one nullable column:
--   role.organization_id IS NULL  -> a global/platform role (ADMIN stays global, deliberately)
--   role.organization_id = <org>  -> owned by that organization; assignable only there
-- Permissions hang off the role, so scoping the role scopes its permissions transitively. Two
-- organizations that need different permissions now hold two roles, and a role always means one
-- thing everywhere it appears.
--
-- This does NOT retroactively split existing shared roles. Every current role becomes global
-- (organization_id null), which is exactly today's behaviour -- so applying this migration alone
-- changes nothing observable. Splitting a shared role is a follow-up data decision, not a
-- migration side effect.
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260910120000_role_organization_scope_rollback.sql
-- Depends on 20260910100000 (fn_caller_organization_id) and 20260910110000 (fn_assign_access v2).
--
-- NOT APPLIED to any live project by the assistant that wrote it.

begin;

alter table admin.role
  add column if not exists organization_id bigint references admin.organization (organization_id);

comment on column admin.role.organization_id is
  'Owning organization, or NULL for a global/platform role available to every organization. Roles are scoped here rather than on role_interface_privilege: permissions hang off the role, so scoping the role scopes its grants, and a role always means the same thing wherever it is assigned.';

create index if not exists idx_role_organization on admin.role (organization_id);

-- Role codes are unique platform-wide today. Keep that: two organizations wanting different
-- permissions create two distinctly-named roles (DTS_LLC_AD_EDITOR, DTS_PVT_AD_EDITOR), which is
-- also what makes them legible in an audit row that carries only a role_id.
-- (Left as-is rather than relaxed to per-organization uniqueness -- relaxing it would let two
-- organizations hold different roles under one code, and every log line naming that code would
-- become ambiguous.)

-- Read: a role is visible if it is global, or belongs to the caller's organization.
drop policy if exists role_select on admin.role;
create policy role_select on admin.role for select to authenticated
using (
  admin.fn_is_active_app_user()
  and (
    organization_id is null
    or organization_id is not distinct from admin.fn_caller_organization_id()
  )
);

-- Write: unchanged confirmed-administrator gate, plus you may only create/modify a role that is
-- global or your own organization's. Note this still lets a confirmed administrator create a
-- global role -- global roles are platform configuration and ADMIN itself is one.
drop policy if exists role_insert on admin.role;
create policy role_insert on admin.role for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['ROLES'], 'CREATE')
  and admin.fn_is_confirmed_administrator()
  and (organization_id is null or organization_id is not distinct from admin.fn_caller_organization_id())
);

drop policy if exists role_update on admin.role;
create policy role_update on admin.role for update to authenticated
using (
  admin.fn_has_any_interface_privilege(array['ROLES'], 'UPDATE')
  and admin.fn_is_confirmed_administrator()
  and (organization_id is null or organization_id is not distinct from admin.fn_caller_organization_id())
)
with check (
  admin.fn_has_any_interface_privilege(array['ROLES'], 'UPDATE')
  and admin.fn_is_confirmed_administrator()
  and (organization_id is null or organization_id is not distinct from admin.fn_caller_organization_id())
);

drop policy if exists role_delete on admin.role;
create policy role_delete on admin.role for delete to authenticated
using (
  admin.fn_has_any_interface_privilege(array['ROLES'], 'DELETE')
  and admin.fn_is_confirmed_administrator()
  and (organization_id is null or organization_id is not distinct from admin.fn_caller_organization_id())
);

-- ============================================================================
-- Enforce the scope where assignment happens.
--
-- A policy cannot do this: fn_assign_access is SECURITY DEFINER, so RLS does not apply inside
-- it. The check has to be written explicitly -- the same reason mfin.actor_may_act_in exists in
-- the MFIN codebase. Without it, an organization-scoped role stays assignable anywhere and the
-- column is decoration.
-- ============================================================================
create or replace function admin.fn_role_assignable_in(
  p_role_id bigint,
  p_organization_id bigint
)
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (
    select 1 from admin.role r
    where r.role_id = p_role_id
      and r.status = true
      and (r.organization_id is null or r.organization_id = p_organization_id)
  );
$$;

comment on function admin.fn_role_assignable_in(bigint, bigint) is
  'True when the role is global, or owned by the given organization. Called inside fn_assign_access, where RLS does not apply.';

revoke all on function admin.fn_role_assignable_in(bigint, bigint) from public;
grant execute on function admin.fn_role_assignable_in(bigint, bigint) to authenticated;

-- Bolt the check onto fn_assign_access without restating its body: a small wrapper is not
-- possible for a same-signature function, so this repeats only the guard by re-declaring the
-- function with one extra validation block inserted after the organization-authority loop.
-- Everything else is byte-identical to 20260910110000's definition.
create or replace function admin.fn_assign_access(
  p_user_ids bigint[],
  p_organization_ids bigint[],
  p_role_id bigint
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_interface_ids bigint[];
  v_created_total int := 0;
  v_reactivated_total int := 0;
  v_row_count int;
  v_user_id bigint;
  v_org_id bigint;
  v_invalid_user_ids bigint[];
  v_invalid_org_ids bigint[];
  v_total_candidates int;
  v_previous_roles bigint[];
  v_resulting_roles bigint[];
  v_audit_ids bigint[] := '{}';
  v_audit_id bigint;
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

  -- Role scope: an organization-owned role cannot be assigned outside its organization.
  select array_agg(o) into v_invalid_org_ids
  from unnest(p_organization_ids) as o
  where not admin.fn_role_assignable_in(p_role_id, o);
  if v_invalid_org_ids is not null then
    raise exception 'This role belongs to a different organization and cannot be assigned there.'
      using detail = jsonb_build_object('role_id', p_role_id, 'rejected_organization_ids', v_invalid_org_ids)::text;
  end if;

  -- One user, one organization.
  select array_agg(u) into v_invalid_user_ids
  from unnest(p_user_ids) as u
  where exists (
    select 1 from admin.app_user au
    where au.user_id = u and not (au.organization_id = any(p_organization_ids))
  );
  if v_invalid_user_ids is not null then
    raise exception 'One or more users do not belong to the requested organization. A user belongs to exactly one organization.'
      using detail = jsonb_build_object('rejected_user_ids', v_invalid_user_ids)::text;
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

      select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
      from admin.user_role ur
      where ur.user_id = v_user_id and ur.organization_id = v_org_id and ur.status = true;

      update admin.user_role ur
      set status = true, updated_at = now()
      where ur.user_id = v_user_id and ur.organization_id = v_org_id
        and ur.role_id = p_role_id and ur.status = false
        and ur.interface_id = any(v_interface_ids);
      get diagnostics v_row_count = row_count;
      v_reactivated_total := v_reactivated_total + v_row_count;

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

      select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
      from admin.user_role ur
      where ur.user_id = v_user_id and ur.organization_id = v_org_id and ur.status = true;

      insert into app_audit.access_change_audit
        (action, actor_user_id, target_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, interface_ids, rows_created, rows_reactivated)
      values
        ('ASSIGN', v_caller_id, v_user_id, v_org_id, p_role_id,
         v_previous_roles, v_resulting_roles, v_interface_ids, v_created_total, v_reactivated_total)
      returning access_change_audit_id into v_audit_id;
      v_audit_ids := v_audit_ids || v_audit_id;

    end loop;
  end loop;

  select count(*) into v_total_candidates
  from admin.application_interface ai
  where ai.interface_id = any(v_interface_ids) and ai.status = true;
  v_total_candidates := v_total_candidates * array_length(p_user_ids, 1) * array_length(p_organization_ids, 1);

  return jsonb_build_object(
    'ok', true,
    'action', 'ASSIGN',
    'audit_reference', v_audit_ids,
    'role_id', p_role_id,
    'affected_table', 'user_role',
    'users_processed', array_length(p_user_ids, 1),
    'organizations_processed', array_length(p_organization_ids, 1),
    'rows_created', v_created_total,
    'rows_reactivated', v_reactivated_total,
    'rows_skipped_existing', greatest(v_total_candidates - v_created_total - v_reactivated_total, 0),
    'completed_at', now()
  );
end;
$$;

revoke all on function admin.fn_assign_access(bigint[], bigint[], bigint) from public;
grant execute on function admin.fn_assign_access(bigint[], bigint[], bigint) to authenticated;

commit;

notify pgrst, 'reload schema';

-- Druthion One -- transactional bulk Remove Access + operation receipts (items 4 and 5).
--
-- THE BUG THIS ALSO FIXES
-- -----------------------
-- fn_assign_access skips a row it has already created using:
--     not exists (select 1 from user_role ur2
--                 where ur2.user_id = ... and ur2.organization_id = ...
--                   and ur2.role_id = ... and ur2.interface_id = ai.interface_id)
-- That anti-join ignores `status`. So once Remove Access deactivates a row (status = false),
-- re-assigning the same role finds the inactive row, skips it, reports rows_created = 0 -- and
-- the user silently gets nothing back. Deactivate-then-reassign is a dead end today.
-- fn_assign_access is replaced below to REACTIVATE instead of skip.
--
-- WHY DEACTIVATE RATHER THAN DELETE
-- user_role carries no created_by/created_at, so a delete leaves no trace of what was removed or
-- by whom -- and item 5 asks for exactly that trace. status = false keeps the row, and
-- access_change_audit records the transition. (Every read path already filters status = true:
-- grants.service.ts, fn_effective_interface_privileges, fn_is_confirmed_administrator.)
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260910110000_access_change_audit_and_removal_rollback.sql
-- Depends on 20260910100000_organization_binding.sql (fn_caller_organization_id).
--
-- NOT APPLIED to any live project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- Append-only audit of access changes.
--
-- The two existing audit tables (impersonation_audit, password_admin_audit) cover impersonation
-- and password actions. Nothing records role assignment or removal, so item 5's "audit
-- reference" and "previous roles" have nowhere to come from. This is that table.
--
-- previous_role_ids / resulting_role_ids are captured INSIDE the same transaction as the change,
-- which is the only place "before" and "after" are both knowable.
-- ============================================================================
create table if not exists app_audit.access_change_audit (
  access_change_audit_id bigint generated always as identity primary key,
  action text not null,
  actor_user_id bigint references admin.app_user (user_id) on delete set null,
  target_user_id bigint references admin.app_user (user_id) on delete set null,
  organization_id bigint not null references admin.organization (organization_id),
  role_id bigint references admin.role (role_id) on delete set null,
  previous_role_ids bigint[] not null default '{}',
  resulting_role_ids bigint[] not null default '{}',
  interface_ids bigint[] not null default '{}',
  rows_created int not null default 0,
  rows_reactivated int not null default 0,
  rows_deactivated int not null default 0,
  rows_unchanged int not null default 0,
  created_at timestamptz not null default now(),
  constraint access_change_audit_action_check check (action in ('ASSIGN', 'REMOVE'))
);

comment on table app_audit.access_change_audit is
  'Append-only record of role assignment and removal. Written only by fn_assign_access/fn_remove_access; no direct client writes (RLS on, no insert policy). access_change_audit_id is the "audit reference" shown in the operation receipt.';

create index if not exists idx_access_change_audit_target on app_audit.access_change_audit (target_user_id);
create index if not exists idx_access_change_audit_actor on app_audit.access_change_audit (actor_user_id);
create index if not exists idx_access_change_audit_org on app_audit.access_change_audit (organization_id);
create index if not exists idx_access_change_audit_created on app_audit.access_change_audit (created_at desc);

alter table app_audit.access_change_audit enable row level security;

-- Read only. No insert/update/delete policy anywhere: with RLS enabled and no applicable policy,
-- Postgres denies the command by default. The security-definer functions below bypass that.
drop policy if exists access_change_audit_select on app_audit.access_change_audit;
create policy access_change_audit_select on app_audit.access_change_audit for select to authenticated
using (
  organization_id is not distinct from admin.fn_caller_organization_id()
  and admin.fn_has_any_interface_privilege(
        array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'READ')
);

-- ============================================================================
-- PART 2 -- Remove Access: one (user, organization, role), every row, one transaction.
--
-- The unit of removal is the ASSIGNMENT, not the interface row. Removing a single interface row
-- would leave a partial role -- a user holding four of a role's six screens, which no screen in
-- the app can express and nobody can reason about later.
--
-- Authorization is the same shape as fn_assign_access: the caller must hold assignment privilege
-- in the target organization specifically. Authority in organization A never reaches into B.
-- ============================================================================
create or replace function admin.fn_remove_access(
  p_user_id bigint,
  p_organization_id bigint,
  p_role_id bigint
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_previous_roles bigint[];
  v_resulting_roles bigint[];
  v_interface_ids bigint[];
  v_deactivated int := 0;
  v_audit_id bigint;
  v_is_admin_role boolean;
  v_remaining_admins int;
begin
  if p_user_id is null or p_organization_id is null or p_role_id is null then
    raise exception 'A user, an organization, and a role are all required.';
  end if;

  select user_id into v_caller_id
  from admin.app_user
  where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  -- Organization-scoped authority -- identical predicate to fn_assign_access.
  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ur.user_id = v_caller_id and ur.organization_id = p_organization_id and ur.status = true
      and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
  ) then
    raise exception 'You do not have permission to remove access in organization %.', p_organization_id
      using detail = jsonb_build_object('unauthorized_organization_id', p_organization_id)::text;
  end if;

  -- "Before" state, captured before anything is written.
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;

  if not (p_role_id = any(v_previous_roles)) then
    raise exception 'That user holds no active assignment for this role in this organization.'
      using detail = jsonb_build_object('user_id', p_user_id, 'organization_id', p_organization_id, 'role_id', p_role_id)::text;
  end if;

  -- Lock-out guard. supabase/RUNBOOK.md exists precisely because one account was the platform's
  -- only System Administrator; there is no in-app path back from removing the last one. Refusing
  -- here is cheaper than an operator-only SQL recovery procedure.
  select (r.role_code = 'ADMIN') into v_is_admin_role
  from admin.role r where r.role_id = p_role_id;

  if v_is_admin_role then
    select count(distinct ur.user_id) into v_remaining_admins
    from admin.user_role ur
    join admin.app_user au on au.user_id = ur.user_id and au.status = true
    where ur.organization_id = p_organization_id and ur.role_id = p_role_id and ur.status = true
      and ur.user_id <> p_user_id;

    if v_remaining_admins = 0 then
      raise exception 'Refusing to remove the last System Administrator in organization % -- no one would be able to grant it back.', p_organization_id
        using detail = jsonb_build_object('organization_id', p_organization_id, 'role_id', p_role_id)::text;
    end if;
  end if;

  -- Which interfaces this removal affects -- recorded for the receipt and the audit row.
  select coalesce(array_agg(distinct ur.interface_id), '{}') into v_interface_ids
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id
    and ur.role_id = p_role_id and ur.status = true;

  -- The removal itself: every matching row, one statement, one transaction.
  update admin.user_role
  set status = false, updated_at = now()
  where user_id = p_user_id and organization_id = p_organization_id
    and role_id = p_role_id and status = true;
  get diagnostics v_deactivated = row_count;

  -- "After" state.
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;

  insert into app_audit.access_change_audit
    (action, actor_user_id, target_user_id, organization_id, role_id,
     previous_role_ids, resulting_role_ids, interface_ids, rows_deactivated)
  values
    ('REMOVE', v_caller_id, p_user_id, p_organization_id, p_role_id,
     v_previous_roles, v_resulting_roles, v_interface_ids, v_deactivated)
  returning access_change_audit_id into v_audit_id;

  return jsonb_build_object(
    'ok', true,
    'action', 'REMOVE',
    'audit_reference', v_audit_id,
    'user_id', p_user_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'affected_table', 'user_role',
    'rows_deactivated', v_deactivated,
    'previous_role_ids', v_previous_roles,
    'resulting_role_ids', v_resulting_roles,
    'interface_ids', v_interface_ids,
    'completed_at', now()
  );
end;
$$;

revoke all on function admin.fn_remove_access(bigint, bigint, bigint) from public;
grant execute on function admin.fn_remove_access(bigint, bigint, bigint) to authenticated;

-- ============================================================================
-- PART 3 -- fn_assign_access: reactivate rather than skip, and emit a receipt.
--
-- Signature is unchanged so the existing AssignAccessTab call site keeps working. The return
-- envelope gains fields; it does not lose any.
-- ============================================================================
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

  -- One user, one organization: reject the pairing here with a readable message rather than
  -- letting fk_user_role_user_org report a raw constraint violation.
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

      -- STEP 1 -- revive rows a previous Remove Access deactivated. Without this the anti-join
      -- in step 2 matches the inactive row, skips it, and the assignment silently does nothing.
      update admin.user_role ur
      set status = true, updated_at = now()
      where ur.user_id = v_user_id and ur.organization_id = v_org_id
        and ur.role_id = p_role_id and ur.status = false
        and ur.interface_id = any(v_interface_ids);
      get diagnostics v_row_count = row_count;
      v_reactivated_total := v_reactivated_total + v_row_count;

      -- STEP 2 -- create what is genuinely missing. user_role has no unique constraint (by
      -- design -- see fn_assign_access's original note), so duplicates are prevented by this
      -- anti-join, which is why step 1 has to run first.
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

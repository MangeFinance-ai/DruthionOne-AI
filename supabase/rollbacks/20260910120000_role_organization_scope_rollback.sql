-- Rollback for 20260910120000_role_organization_scope.sql
--
-- ⚠️ Dropping role.organization_id discards which organization each role belonged to. If any
-- role has been scoped, snapshot the mapping first:
--     \copy (select role_id, role_code, organization_id from admin.role) to 'role_scope.csv' csv header
-- After rollback every role is global again, so a scoped role becomes assignable in every
-- organization -- check nothing is relying on the isolation before running this.
--
-- fn_assign_access is restored to its 20260910110000 definition (audit + reactivate retained,
-- role-scope check removed). Roll back 20260910110000 afterwards if you want the original.

begin;

-- fn_assign_access without the role-scope guard, otherwise identical to 20260910110000.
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

drop function if exists admin.fn_role_assignable_in(bigint, bigint);

-- role policies, restored to their 20260906150000 shape.
drop policy if exists role_select on admin.role;
create policy role_select on admin.role for select to authenticated
  using (admin.fn_is_active_app_user());

drop policy if exists role_insert on admin.role;
create policy role_insert on admin.role for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['ROLES'], 'CREATE') and admin.fn_is_confirmed_administrator());

drop policy if exists role_update on admin.role;
create policy role_update on admin.role for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['ROLES'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['ROLES'], 'UPDATE') and admin.fn_is_confirmed_administrator());

drop policy if exists role_delete on admin.role;
create policy role_delete on admin.role for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['ROLES'], 'DELETE') and admin.fn_is_confirmed_administrator());

drop index if exists admin.idx_role_organization;
alter table admin.role drop column if exists organization_id;

commit;

notify pgrst, 'reload schema';

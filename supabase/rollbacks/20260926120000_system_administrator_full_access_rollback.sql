-- Rollback for 20260926120000_system_administrator_full_access.sql
--
-- ⚠️ RESTORES THE PRE-MIGRATION STATE, INCLUDING BOTH ESCALATION HOLES ITS FORWARD FILE CLOSED.
--    After this runs: any user holding ordinary read access to USER_ROLES/ACCESS_ASSIGNMENTS/
--    ACCESS_USER_ASSIGNMENTS in their own organization can once again grant themselves (or
--    anyone) the global ADMIN role -- via fn_assign_access() AND via a direct admin.user_role
--    insert/update. A confirmed administrator's effective access reverts to whatever
--    role_interface_privilege rows happen to be stored for their role, with no automatic
--    coverage of interfaces registered after those rows were written. Do not run this against a
--    database anyone believes to be free of that escalation path.

begin;

set local check_function_bodies = off;

-- ============================================================================
-- Reverse of PART 6 -- restore user_role_insert/user_role_update to their pre-migration text
-- (verified live immediately before the forward migration was written: no organization_id
-- clause, no role_code guard -- privilege check only).
-- ============================================================================
drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE')
);

drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
using (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
)
with check (
  admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE')
);

-- ============================================================================
-- Reverse of PART 5 -- restore fn_assign_access to its pre-migration body (no ADMIN-assignment
-- guard). Byte-identical to what pg_get_functiondef() returned before the forward migration
-- touched it.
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
-- Reverse of PART 4 -- drop the new frontend RPC.
-- ============================================================================
drop function if exists admin.fn_all_active_interfaces_as_grants();

-- ============================================================================
-- Reverse of PART 3 -- restore fn_effective_interface_privileges to its pre-migration two-arm
-- body (no admin bypass arm).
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
  where p.privilege_code = 'FULL_ACCESS';
$function$;

revoke all on function admin.fn_effective_interface_privileges(bigint, bigint) from public;
grant execute on function admin.fn_effective_interface_privileges(bigint, bigint) to authenticated;

-- ============================================================================
-- Reverse of PART 2 -- restore fn_is_confirmed_administrator's original inlined body (no
-- delegation to fn_user_holds_admin_role).
-- ============================================================================
create or replace function admin.fn_is_confirmed_administrator()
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
    where au.auth_user_id = auth.uid() and au.status = true
  );
$function$;

revoke all on function admin.fn_is_confirmed_administrator() from public;
grant execute on function admin.fn_is_confirmed_administrator() to authenticated;

-- ============================================================================
-- Reverse of PART 1 -- drop the helper function.
-- ============================================================================
drop function if exists admin.fn_user_holds_admin_role(bigint);

commit;

notify pgrst, 'reload schema';

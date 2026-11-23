-- WFO employee provisioning already has its own active-organization, application, role and
-- dominance checks. Do not route its final role write through the Administration Hub entry
-- point, which additionally requires USER_ROLES / ACCESS_ASSIGNMENTS Hub interfaces.
--
-- DEPENDS ON: 20260930303000 and 20260930304000.
-- ROLLBACK: supabase/rollbacks/20260930304500_wfo_employee_role_materialization_rollback.sql

begin;

do $$
declare v_md5 text;
begin
  if to_regprocedure('wfo.fn_provision_employee(jsonb)') is null
     or to_regprocedure('wfo.fn_grant_employee_role(uuid,bigint,bigint)') is null
     or to_regprocedure('admin.fn_role_within_caller_authority(bigint,bigint)') is null
     or to_regprocedure('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)') is null then
    raise exception '20260930304500 requires the WFO employee foundation and Auth-UUID RBAC migrations.';
  end if;
  if to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is not null then
    raise exception '20260930304500: wfo.fn_materialize_employee_role already exists; reconcile before applying.';
  end if;
  if to_regprocedure('wfo.fn_employee_access_within_caller_authority(uuid,bigint)') is not null then
    raise exception '20260930304500: wfo.fn_employee_access_within_caller_authority already exists; reconcile before applying.';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5
  from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  if v_md5 <> '5b0cf9b5354831b5970c8c14aaf5b493' then
    raise exception '20260930304500: wfo.fn_provision_employee changed since 303000 (current md5 %); refusing to overwrite it.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5
  from pg_proc p where p.oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure;
  if v_md5 <> 'cb3582a253fac37e0b89b08b03274b39' then
    raise exception '20260930304500: wfo.fn_grant_employee_role changed since 300000 (current md5 %); refusing to overwrite it.', v_md5;
  end if;
end $$;

create function wfo.fn_employee_access_within_caller_authority(p_target_auth_user_id uuid, p_organization_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select coalesce(
     auth.uid() is not null
     and p_target_auth_user_id is not null
     and p_target_auth_user_id <> auth.uid()
     and admin.fn_caller_organization_id() = p_organization_id
     and admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE')
     and admin.fn_auth_user_is_active(p_target_auth_user_id)
     and exists (
       select 1 from admin.user_organization uo
       where uo.auth_user_id = p_target_auth_user_id
         and uo.organization_id = p_organization_id
         and uo.status = true
     )
     and not exists (
       select 1
       from admin.fn_effective_interface_privileges(p_target_auth_user_id, p_organization_id) target_access
       where not exists (
         select 1
         from admin.fn_effective_interface_privileges(auth.uid(), p_organization_id) caller_access
         where caller_access.interface_id = target_access.interface_id
           and caller_access.privilege_id = target_access.privilege_id
       )
     ),
     false
  );
$function$;

revoke all on function wfo.fn_employee_access_within_caller_authority(uuid, bigint) from public, anon, authenticated, service_role;
grant execute on function wfo.fn_employee_access_within_caller_authority(uuid, bigint) to postgres;

-- Internal WFO-only materializer. Every externally callable WFO function must authorize its
-- business operation before calling this postgres-only primitive.
create function wfo.fn_materialize_employee_role(p_target_auth_user_id uuid, p_organization_id bigint, p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_target_user_id bigint;
  v_actor_user_id bigint := admin.fn_legacy_user_id_for(auth.uid());
  v_rows integer := 0;
begin
  if auth.uid() is null or p_target_auth_user_id is null or p_organization_id is null or p_role_id is null then
    raise exception 'Authentication, target login, organization and role are required.' using errcode = '23514';
  end if;
  if admin.fn_caller_organization_id() is distinct from p_organization_id then
    raise exception 'You cannot assign employee access outside the active organization.' using errcode = '42501';
  end if;
  if p_target_auth_user_id = auth.uid() then
    raise exception 'You cannot change your own application access.' using errcode = '42501';
  end if;

  select au.user_id into v_target_user_id
  from admin.app_user au
  where au.auth_user_id = p_target_auth_user_id
    and au.status = true;
  if v_target_user_id is null or not admin.fn_auth_user_is_active(p_target_auth_user_id) then
    raise exception 'The target login is missing or inactive.' using errcode = 'P0002';
  end if;
  if not exists (
    select 1 from admin.user_organization uo
    where uo.auth_user_id = p_target_auth_user_id
      and uo.organization_id = p_organization_id
      and uo.status = true
  ) then
    raise exception 'The target login is not an active member of this organization.' using errcode = '42501';
  end if;
  if not exists (
    select 1
    from admin.role r
    join admin.organization_role oro
      on oro.role_id = r.role_id
     and oro.organization_id = p_organization_id
     and oro.status = true
    where r.role_id = p_role_id
      and r.status = true
      and r.role_code <> 'ADMIN'
      and (r.organization_id = p_organization_id or (r.organization_id is null and r.org_assignable))
  ) then
    raise exception 'Role % is not assignable in this organization.', p_role_id using errcode = '42501';
  end if;
  if not admin.fn_role_within_caller_authority(p_role_id, p_organization_id) then
    raise exception 'Role % is beyond your own authority and cannot be granted.', p_role_id using errcode = '42501';
  end if;

  insert into admin.user_role (
    user_id, auth_user_id, role_id, organization_id,
    application_id, module_id, interface_id, status,
    assigned_by, assigned_by_auth_user_id
  )
  select
    v_target_user_id, p_target_auth_user_id, p_role_id, p_organization_id,
    ai.application_id, ai.module_id, ai.interface_id, true,
    v_actor_user_id, auth.uid()
  from admin.role_interface_privilege rip
  join admin.application_interface ai
    on ai.interface_id = rip.interface_id
   and ai.status = true
  join admin.application_module am
    on am.module_id = ai.module_id
   and am.application_id = ai.application_id
   and am.status = true
  join admin.application a
    on a.application_id = ai.application_id
   and a.status = true
  join admin.organization_application oa
    on oa.organization_id = p_organization_id
   and oa.application_id = ai.application_id
   and oa.status = true
  join admin.role_application ra
    on ra.role_id = p_role_id
   and ra.application_id = ai.application_id
   and ra.status = true
  where rip.role_id = p_role_id
    and rip.status = true
    and rip.effect = 'ALLOW'
    and admin.fn_is_valid_user_role_assignment(
      v_target_user_id, p_role_id, p_organization_id,
      ai.application_id, ai.module_id, ai.interface_id
    )
    and not exists (
      select 1
      from admin.user_role existing
      where existing.auth_user_id = p_target_auth_user_id
        and existing.organization_id = p_organization_id
        and existing.role_id = p_role_id
        and existing.interface_id = ai.interface_id
        and existing.status = true
    );

  get diagnostics v_rows = row_count;
  return jsonb_build_object('role_id', p_role_id, 'rows_created', v_rows);
end;
$function$;

revoke all on function wfo.fn_materialize_employee_role(uuid, bigint, bigint) from public, anon, authenticated, service_role;
grant execute on function wfo.fn_materialize_employee_role(uuid, bigint, bigint) to postgres;

-- Change exactly one call in the captured 303000 function body. This avoids copying a large
-- security-definer function into a hotfix and the md5 guard makes the replacement fail closed.
do $$
declare
  v_def text;
  v_old constant text := 'v_assign := admin.fn_assign_access(array[v_profile], array[v_org], v_entry.role_id);';
  v_new constant text := 'v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id);';
begin
  select pg_get_functiondef('wfo.fn_provision_employee(jsonb)'::regprocedure) into v_def;
  if position(v_old in v_def) = 0 then
    raise exception '20260930304500: the expected Administration Hub assignment call was not found.';
  end if;
  execute replace(v_def, v_old, v_new);
end $$;

-- The existing-employee Access and Roles screen had the same hidden Hub dependency twice: once
-- while writing the role and again in the post-write dominance check. Keep its WFO authorization
-- and replace only those two shared-Hub calls.
do $$
declare
  v_def text;
  v_old_assign constant text := 'v_assign := admin.fn_assign_access(array[v_profile], array[v_org], p_role_id);';
  v_new_assign constant text := 'v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, p_role_id);';
  v_old_dominance constant text := 'if not admin.fn_can_reset_user_credentials(v_profile) then';
  v_new_dominance constant text := 'if not wfo.fn_employee_access_within_caller_authority(v_auth, v_org) then';
begin
  select pg_get_functiondef('wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure) into v_def;
  if position(v_old_assign in v_def) = 0 or position(v_old_dominance in v_def) = 0 then
    raise exception '20260930304500: the expected WFO employee-role Hub calls were not found.';
  end if;
  execute replace(replace(v_def, v_old_assign, v_new_assign), v_old_dominance, v_new_dominance);
end $$;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5
  from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  if v_md5 <> '1955c3209c35671a0dcb05b9a7f9845e' then
    raise exception '20260930304500 post-condition: unexpected wfo.fn_provision_employee body (md5 %).', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5
  from pg_proc p where p.oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure;
  if v_md5 <> 'b2711e69b7cc6e1cb91ed661197051f5' then
    raise exception '20260930304500 post-condition: unexpected wfo.fn_grant_employee_role body (md5 %).', v_md5;
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE') then
    raise exception '20260930304500 post-condition: the internal WFO role materializer is externally executable.';
  end if;
  if has_function_privilege('authenticated', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE') then
    raise exception '20260930304500 post-condition: the WFO dominance helper is externally executable.';
  end if;
end $$;

commit;

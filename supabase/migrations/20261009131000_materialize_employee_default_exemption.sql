-- Druthion One -- EMPLOYEE needs no authority in wfo.fn_materialize_employee_role either (companion to 20261009130000). Generated from the LIVE definition captured 2026-10-09, md5-guarded.
-- Every other role must still be within the caller's own authority; the refusal now reads 'You cannot assign role <name>.' (42501), the same as fn_provision_employee.
begin;
do $pre$ begin
  if md5(pg_get_functiondef('wfo.fn_materialize_employee_role(uuid,bigint,bigint)'::regprocedure)) <> 'aef55cf88680378dc5bcc97929cd16d3' then raise exception 'PRECONDITION: the live fn_materialize_employee_role is not the definition this migration was generated from. Nothing was changed.'; end if;
end $pre$;
CREATE OR REPLACE FUNCTION wfo.fn_materialize_employee_role(p_target_auth_user_id uuid, p_organization_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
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
  if not admin.fn_auth_account_usable(p_target_auth_user_id) then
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
  -- EMPLOYEE (the default persona, self-service only) needs no authority; every OTHER role must be within the caller's own authority.
  if not (p_role_id is not distinct from wfo.fn_default_employee_role(p_organization_id) or admin.fn_role_within_caller_authority(p_role_id, p_organization_id)) then
    raise exception 'You cannot assign role %.', coalesce((select r.role_name from admin.role r where r.role_id = p_role_id), p_role_id::text) using errcode = '42501';
  end if;
  -- ZERO-GRANT REFUSAL: a role that would grant nothing here (no active interface grants, or none provisioned to the organization) is refused, never reported as success.
  if not exists (
    select 1 from admin.role_interface_privilege rip
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status = true
    join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status = true
    join admin.organization_application oa on oa.organization_id = p_organization_id and oa.application_id = ai.application_id and oa.status = true
    join admin.role_application ra on ra.role_id = p_role_id and ra.application_id = ai.application_id and ra.status = true
    where rip.role_id = p_role_id and rip.status = true and rip.effect = 'ALLOW'
  ) then
    raise exception 'Role % grants no interface in organization % (no active interface grants, or none of its applications is provisioned there); nothing was assigned.', p_role_id, p_organization_id using errcode = '23514';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('admin.user_role:' || p_target_auth_user_id::text || ':' || p_organization_id::text || ':' || p_role_id::text, 0));
  insert into admin.user_role (
    auth_user_id,
    role_id,
    organization_id,
    application_id,
    module_id,
    interface_id,
    status,
    assigned_by_auth_user_id
  )
  select distinct
    p_target_auth_user_id,
    p_role_id,
    p_organization_id,
    ai.application_id,
    ai.module_id,
    ai.interface_id,
    true,
    auth.uid()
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
      p_target_auth_user_id,
      p_role_id,
      p_organization_id,
      ai.application_id,
      ai.module_id,
      ai.interface_id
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
  return jsonb_build_object(
    'role_id', p_role_id,
    'rows_created', v_rows
  );
end;
$function$
;
do $post$ begin
  if pg_get_functiondef('wfo.fn_materialize_employee_role(uuid,bigint,bigint)'::regprocedure) like '%beyond your own authority%' or has_function_privilege('anon', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'execute') then raise exception 'POSTCHECK failed. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;

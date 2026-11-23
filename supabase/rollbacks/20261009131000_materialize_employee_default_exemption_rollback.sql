-- Rollback for 20261009131000: restores fn_materialize_employee_role to the exact definition captured before (refuses if it changed since).
begin;
do $pre$ begin
  if md5(pg_get_functiondef('wfo.fn_materialize_employee_role(uuid,bigint,bigint)'::regprocedure)) <> '871f3560338966bb9bddef339d8affcc' then raise exception 'ROLLBACK PRECONDITION: the function changed since the migration. Nothing was changed.'; end if;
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
  if not admin.fn_role_within_caller_authority(p_role_id, p_organization_id) then
    raise exception 'Role % is beyond your own authority and cannot be granted.', p_role_id using errcode = '42501';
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
notify pgrst, 'reload schema';
commit;

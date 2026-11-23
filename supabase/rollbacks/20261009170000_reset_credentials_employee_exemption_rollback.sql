-- Rollback for 20261009170000: restores the exact live definition captured 2026-10-09 (no EMPLOYEE exemption).
begin;
do $pre$ begin
  if pg_get_functiondef('admin.fn_can_reset_user_credentials(uuid)'::regprocedure) !~ 'role_code = ''EMPLOYEE''' then raise exception 'ROLLBACK PRECONDITION: the exemption is not installed. Nothing was changed.'; end if;
end $pre$;

CREATE OR REPLACE FUNCTION admin.fn_can_reset_user_credentials(p_target_auth_user_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'pg_temp'
AS $function$
declare
  v_caller uuid := auth.uid();
  v_target uuid := p_target_auth_user_id;
  v_home   bigint;
  v_org    bigint;
  v_more   boolean := false;
begin
  if v_caller is null or p_target_auth_user_id is null then
    return false;
  end if;
  if not admin.fn_auth_user_is_active(v_caller) then
    return false;
  end if;
  -- The target's home organization: its primary active membership, else its employee record's organization.
  select coalesce(
           (select uo.organization_id from admin.user_organization uo where uo.auth_user_id = v_target and uo.status = true order by uo.is_primary desc, uo.created_at limit 1),
           (select e.organization_id from wfo.wfo_employee e where e.auth_user_id = v_target order by e.created_at limit 1))
    into v_home;
  if v_target is null or v_home is null then
    return false;
  end if;
  if v_target = v_caller then
    return false;
  end if;
  if not admin.fn_can_manage_user_organization(v_home, 'UPDATE') then
    return false;
  end if;
  for v_org in
    select v_home
    union
    select ur.organization_id from admin.user_role ur
     where ur.auth_user_id = v_target and ur.status = true and ur.organization_id is not null
    union
    select uo.organization_id from admin.user_organization uo
     where uo.auth_user_id = v_target and uo.status = true and uo.organization_id is not null
  loop
    if exists (
      select 1
      from admin.fn_effective_interface_privileges(v_target, v_org) t
      where not exists (
        select 1
        from admin.fn_effective_interface_privileges(v_caller, v_org) c
        where c.interface_id = t.interface_id and c.privilege_id = t.privilege_id
      )
    ) then
      return false;
    end if;
    if not v_more and exists (
      select 1
      from admin.fn_effective_interface_privileges(v_caller, v_org) c
      where not exists (
        select 1
        from admin.fn_effective_interface_privileges(v_target, v_org) t
        where t.interface_id = c.interface_id and t.privilege_id = c.privilege_id
      )
    ) then
      v_more := true;
    end if;
  end loop;
  return v_more;
end;
$function$;

revoke all on function admin.fn_can_reset_user_credentials(uuid) from public, anon;
notify pgrst, 'reload schema';
commit;

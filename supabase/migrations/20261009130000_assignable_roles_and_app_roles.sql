-- Druthion One -- ACCESS AND ROLES step: every role per application, EMPLOYEE by default. (pilot; generated from the LIVE definitions captured 2026-10-09, md5-guarded)
--  * wfo.fn_assignable_roles(): no longer HIDES roles the caller does not fully hold. Every role the organization has enabled is returned, with is_default (EMPLOYEE) and can_assign
--    (EMPLOYEE, or within the caller's authority). The wizard shows the others disabled ("Not assignable by you"). The server still refuses them (below).
--  * wfo.fn_provision_employee(): accepts app_roles {"<application_id>": role_id | null} (merged into access); EMPLOYEE is granted by default with NO authority check; any other role beyond the
--    caller's authority is refused with 42501 'You cannot assign role <name>.' -- never dropped silently.
--  * wfo.fn_can_provision_employee_login(uuid,bigint): the strict-dominance gate EXEMPTS EMPLOYEE's own privileges (otherwise an administrator who does not hold EMPLOYEE could never create a login).
-- NOT changed: fn_effective_interface_privileges, fn_role_within_caller_authority, RLS. The admin.fn_provision_employee_from_request flow (approval requests) is a different function and is untouched.
begin;
do $pre$ begin
  if md5(pg_get_functiondef('wfo.fn_assignable_roles()'::regprocedure)) <> 'a66141dc990a6688b6bab1b8f7211a66' then raise exception 'PRECONDITION: the live wfo.fn_assignable_roles is not the definition this migration was generated from. Nothing was changed.'; end if;
  if md5(pg_get_functiondef('wfo.fn_provision_employee(jsonb)'::regprocedure)) <> 'e3cf8a1efd55bb9e998f3cab05f670cb' then raise exception 'PRECONDITION: the live wfo.fn_provision_employee is not the definition this migration was generated from. Nothing was changed.'; end if;
  if md5(pg_get_functiondef('wfo.fn_can_provision_employee_login(uuid,bigint)'::regprocedure)) <> '2ce6fbdc08dea0f7b9759f9219f9aed5' then raise exception 'PRECONDITION: the live wfo.fn_can_provision_employee_login is not the definition this migration was generated from. Nothing was changed.'; end if;
end $pre$;

drop function wfo.fn_assignable_roles();
CREATE OR REPLACE FUNCTION wfo.fn_assignable_roles()
 RETURNS TABLE(application_id bigint, application_code text, application_name text, role_id bigint, role_code text, role_name text, role_scope text, is_default boolean, can_assign boolean, access_preview jsonb)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if auth.uid() is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not (wfo.fn_can_provision_employee(true) or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE')) then
    raise exception 'You are not authorized to assign application roles in this organization.' using errcode = '42501';
  end if;
  return query
  select a.application_id, a.application_code::text, a.application_name::text, r.role_id, r.role_code::text, r.role_name::text,
         case when r.organization_id is null then 'global' else 'company' end,
         (r.role_code = 'EMPLOYEE'),
         (r.role_code = 'EMPLOYEE' or admin.fn_role_within_caller_authority(r.role_id, v_org)),
         coalesce((
           select jsonb_agg(jsonb_build_object(
             'interface_id', x.interface_id,
             'interface_code', x.interface_code,
             'interface_name', x.interface_name,
             'privileges', to_jsonb(x.privileges)
           ) order by x.interface_name, x.interface_id)
           from (
             select ai2.interface_id, ai2.interface_code::text, ai2.interface_name::text,
                    array_agg(distinct coalesce(cp.privilege_code, p.privilege_code)::text
                              order by coalesce(cp.privilege_code, p.privilege_code)::text) as privileges
             from admin.role_interface_privilege rip2
             join admin.application_interface ai2 on ai2.interface_id = rip2.interface_id and ai2.application_id = a.application_id and ai2.status = true
             join admin.privilege p on p.privilege_id = rip2.privilege_id
             left join admin.privilege cp on p.privilege_code = 'FULL_ACCESS' and cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE', 'APPROVE')
             where rip2.role_id = r.role_id and rip2.status = true and rip2.effect = 'ALLOW'
               and not exists (
                 select 1
                 from admin.role_interface_privilege deny
                 join admin.privilege dp on dp.privilege_id = deny.privilege_id
                 where deny.role_id = r.role_id and deny.interface_id = rip2.interface_id
                   and deny.status = true and deny.effect = 'DENY'
                   and (dp.privilege_code = 'FULL_ACCESS' or dp.privilege_code = coalesce(cp.privilege_code, p.privilege_code))
               )
             group by ai2.interface_id, ai2.interface_code, ai2.interface_name
           ) x
         ), '[]'::jsonb)
  from admin.application a
  join admin.role_application ra on ra.application_id = a.application_id and ra.status = true
  join admin.role r on r.role_id = ra.role_id and r.status = true
  join admin.organization_role oro on oro.organization_id = v_org and oro.role_id = r.role_id and oro.status = true
  where a.status = true
    and admin.fn_effective_organization_application(v_org, a.application_id)
    and r.role_code not in ('ADMIN', 'PLATFORM_ADMINISTRATOR', 'ORG_ADMIN', 'DTS_CORE_ADMIN')
    and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
  order by a.application_name, r.role_name;
end;
$function$;

revoke all on function wfo.fn_assignable_roles() from public, anon;
grant execute on function wfo.fn_assignable_roles() to authenticated;

CREATE OR REPLACE FUNCTION wfo.fn_provision_employee(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_caller   uuid := auth.uid();
  v_org      bigint := admin.fn_caller_organization_id();
  v_emp_json jsonb := p_payload -> 'employee';
  v_mode     text := coalesce(nullif(btrim(p_payload -> 'login' ->> 'mode'), ''), 'none');
  v_auth     uuid := nullif(p_payload -> 'login' ->> 'auth_user_id', '')::uuid;
  v_login    text := lower(btrim(coalesce(p_payload -> 'login' ->> 'login_email', '')));
  v_access   jsonb := coalesce(p_payload -> 'access', '[]'::jsonb);
  v_entry    record;
  v_emp      uuid;
  v_emp_no   text;
  v_assign   jsonb;
  v_rows     integer;
  v_granted  integer := 0;
  v_req      text := nullif(btrim(p_payload -> 'login' ->> 'request_id'), '');
  v_emp_id   uuid := nullif(p_payload ->> 'employee_id', '')::uuid;
  v_found    record;
  v_client   uuid := nullif(p_payload ->> 'client_request_id', '')::uuid;
  v_replay   record;
  v_persona  bigint;
begin
  -- app_roles {"<application_id>": role_id | null}: the wizard's one-role-per-application picks, merged into `access` (null = No access). A selected role is never dropped silently: it is validated below like any other.
  if jsonb_typeof(p_payload -> 'app_roles') = 'object' then
    v_access := v_access || coalesce((select jsonb_agg(jsonb_build_object('application_id', k.key::bigint, 'role_id', k.value::bigint)) from jsonb_each_text(p_payload -> 'app_roles') k where k.value is not null and k.value <> ''), '[]'::jsonb);
  end if;
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if v_mode not in ('none', 'new', 'add') then
    raise exception 'Unsupported login mode.' using errcode = '23514';
  end if;
  if not wfo.fn_can_provision_employee(v_mode <> 'none') then
    raise exception 'Not authorized to create an employee%.', case when v_mode <> 'none' then ' with an application login' else '' end
      using errcode = '42501';
  end if;
  if v_client is not null and v_mode <> 'add' then
    select e.employee_id, e.employee_number, e.auth_user_id into v_replay
    from wfo.wfo_employee e where e.organization_id = v_org and e.creation_request_id = v_client;
    if found then
      if v_mode = 'none' then
        return jsonb_build_object('employee_id', v_replay.employee_id, 'employee_number', v_replay.employee_number,
          'login_mode', case when v_replay.auth_user_id is null then 'none' else 'new' end,
          'auth_user_id', v_replay.auth_user_id, 'roles_granted', 0, 'replayed', true);
      end if;
      raise exception 'This request was already processed.' using errcode = '23505';
    end if;
  end if;
  if v_mode = 'add' and v_emp_id is null then
    raise exception 'An employee is required.' using errcode = '23514';
  end if;
  if v_mode <> 'add' and v_emp_json is null then
    raise exception 'Employee details are required.' using errcode = '23514';
  end if;
  if v_mode = 'none' and jsonb_array_length(v_access) > 0 then
    raise exception 'Application roles require an application login.' using errcode = '23514';
  end if;
  if v_mode <> 'none' and v_auth is null then
    raise exception 'A login identity is required.' using errcode = '23514';
  end if;
  -- DEFAULT PERSONA: a person who is given a LOGIN receives EMPLOYEE when wfo.fn_default_employee_role says Workforce Ops is provisioned and EMPLOYEE is enabled here
  -- (never enabled on the caller's behalf; a deliberately disabled enablement yields NULL) AND the caller is within authority to grant it (a caller who cannot grant EMPLOYEE does not fail the whole hire; the default is simply not applied). It is added BEFORE the checks below, so it passes the same rules as any requested role.
  if v_mode in ('new', 'add') then
    v_persona := wfo.fn_default_employee_role(v_org);
    if v_persona is not null
       and not exists (select 1 from jsonb_array_elements(v_access) e where (e ->> 'role_id')::bigint = v_persona) then
      v_access := v_access || jsonb_build_array(jsonb_build_object(
        'application_id', (select ra.application_id from admin.role_application ra join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' where ra.role_id = v_persona and ra.status limit 1),
        'role_id', v_persona));
    end if;
  end if;
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e
  loop
    if v_entry.application_id is null or v_entry.role_id is null then
      raise exception 'Every access entry needs an application and a role.' using errcode = '23514';
    end if;
    if not admin.fn_effective_organization_application(v_org, v_entry.application_id) then
      raise exception 'Application % is not provisioned to this organization.', v_entry.application_id using errcode = '42501';
    end if;
    if not exists (
      select 1 from admin.role r
      join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = v_entry.application_id and ra.status = true
      where r.role_id = v_entry.role_id and r.status = true and r.role_code <> 'ADMIN'
        and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    ) then
      raise exception 'Role % cannot be assigned for application % in this organization.', v_entry.role_id, v_entry.application_id using errcode = '42501';
    end if;
    if not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_entry.role_id and oro.status = true) then
      raise exception 'Role % is not enabled for this organization.', v_entry.role_id using errcode = '42501';
    end if;
    -- EMPLOYEE (the default persona, self-service only) needs no authority; every OTHER role must be within the caller's own authority.
    if not (v_entry.role_id is not distinct from wfo.fn_default_employee_role(v_org) or admin.fn_role_within_caller_authority(v_entry.role_id, v_org)) then
      raise exception 'You cannot assign role %.', coalesce((select r.role_name from admin.role r where r.role_id = v_entry.role_id), v_entry.role_id::text) using errcode = '42501';
    end if;
  end loop;
  if v_mode = 'new' then
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_auth) or exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_auth) then
      raise exception 'That login identity is already in use.' using errcode = '23505';
    end if;
    insert into admin.user_organization (auth_user_id, organization_id, is_primary, status) values (v_auth, v_org, true, true);
  elsif v_mode = 'add' then
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    select e.employee_id, e.auth_user_id, e.employment_status, e.first_name, e.last_name, e.preferred_name, e.work_email, e.work_phone
      into v_found
    from wfo.wfo_employee e
    where e.employee_id = v_emp_id and e.organization_id = v_org
    for update;
    if not found then
      raise exception 'Employee not found in this organization.' using errcode = 'P0002';
    end if;
    if v_found.auth_user_id is not null then
      raise exception 'That employee already has a login.' using errcode = '23505';
    end if;
    if v_found.employment_status = 'terminated' then
      raise exception 'A terminated employee cannot be given a login.' using errcode = '23514';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_auth) or exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_auth) then
      raise exception 'That login identity is already in use.' using errcode = '23505';
    end if;
    insert into admin.user_organization (auth_user_id, organization_id, is_primary, status) values (v_auth, v_org, true, true);
  end if;
  if v_mode = 'add' then
    update wfo.wfo_employee set auth_user_id = v_auth where employee_id = v_emp_id and organization_id = v_org;
    v_emp := v_emp_id;
  else
    v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end, v_emp_json);
    perform wfo.fn_write_employee_profile(v_org, v_emp, p_payload);
    if v_client is not null then
      update wfo.wfo_employee set creation_request_id = v_client where employee_id = v_emp and organization_id = v_org;
    end if;
  end if;
  select e.employee_number into v_emp_no from wfo.wfo_employee e where e.employee_id = v_emp;
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e order by 1, 2
  loop
    v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_caller, v_auth, v_org, v_entry.role_id, '{}', array[v_entry.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_entry.role_id and ur.status = true) then
      raise exception 'Role % could not be granted for application %.', v_entry.role_id, v_entry.application_id;
    end if;
    v_granted := v_granted + 1;
  end loop;
  if v_mode in ('new', 'add') then
    if not wfo.fn_can_provision_employee_login(v_auth, v_org) then
      raise exception 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' using errcode = '42501';
    end if;
    insert into admin.user_activation_event (auth_user_id, event_type, metadata)
    values (v_auth, 'PASSWORD_SET_BY_ADMIN', jsonb_build_object(
      'actor_auth_user_id', v_caller, 'must_change_password', true, 'via', 'provision-employee', 'request_id', v_req));
  end if;
  return jsonb_build_object(
    'employee_id', v_emp,
    'employee_number', v_emp_no,
    'login_mode', v_mode,
    'auth_user_id', case when v_mode = 'none' then null else v_auth end,
    'roles_granted', v_granted
  );
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_can_provision_employee_login(p_target_auth_user_id uuid, p_organization_id bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_caller uuid := auth.uid();
begin
  if v_caller is null or p_target_auth_user_id is null or p_organization_id is null then
    return false;
  end if;
  if p_target_auth_user_id = v_caller then
    return false;
  end if;

  -- 1. the caller holds WFO employee-provisioning-with-login authority at all (unchanged, 20260930302000).
  if not wfo.fn_can_provision_employee(true) then
    return false;
  end if;

  -- 2. no cross-organization provisioning: the caller's OWN active organization must be the target organization.
  if admin.fn_caller_organization_id() is distinct from p_organization_id then
    return false;
  end if;

  -- 3. the target Auth identity is an ACTIVE member of that same organization.
  if not exists (
    select 1 from admin.user_organization uo
    where uo.auth_user_id = p_target_auth_user_id and uo.organization_id = p_organization_id and uo.status = true
  ) then
    return false;
  end if;

  -- 4. strict dominance, scoped to THIS organization only: the target must hold no effective privilege here the caller lacks here.
  if exists (
    select 1
    from admin.fn_effective_interface_privileges(p_target_auth_user_id, p_organization_id) t
    where not exists (
      select 1
      from admin.fn_effective_interface_privileges(v_caller, p_organization_id) c
      where c.interface_id = t.interface_id and c.privilege_id = t.privilege_id
    )
    -- EMPLOYEE's own (self-service) privileges are exempt: every login is an employee, so they are never "more than the caller's own".
    and not exists (
      select 1 from admin.role_interface_privilege rip join admin.role er on er.role_id = rip.role_id and er.role_code = 'EMPLOYEE' and er.organization_id is null
      where rip.interface_id = t.interface_id and rip.privilege_id = t.privilege_id and rip.status and rip.effect = 'ALLOW'
    )
  ) then
    return false;
  end if;

  return true;
end;
$function$;

do $post$ begin
  if not exists (select 1 from pg_proc p where p.oid = 'wfo.fn_assignable_roles()'::regprocedure and pg_get_function_result(p.oid) like '%is_default boolean, can_assign boolean%') then raise exception 'POSTCHECK: fn_assignable_roles columns. Rolling back.'; end if;
  if has_function_privilege('anon', 'wfo.fn_assignable_roles()', 'execute') or not has_function_privilege('authenticated', 'wfo.fn_assignable_roles()', 'execute') then raise exception 'POSTCHECK: fn_assignable_roles ACL. Rolling back.'; end if;
  if pg_get_functiondef('wfo.fn_provision_employee(jsonb)'::regprocedure) like '%beyond your own authority%' or pg_get_functiondef('wfo.fn_provision_employee(jsonb)'::regprocedure) not like '%app_roles%' then raise exception 'POSTCHECK: fn_provision_employee not patched. Rolling back.'; end if;
  if pg_get_functiondef('wfo.fn_can_provision_employee_login(uuid,bigint)'::regprocedure) not like '%EMPLOYEE''s own (self-service) privileges are exempt%' then raise exception 'POSTCHECK: gate not patched. Rolling back.'; end if;
  if pg_get_functiondef('wfo.fn_assignable_roles()'::regprocedure) ~ 'fn_role_within_caller_authority\(r.role_id, v_org\)\s*\n\s*order' then raise exception 'POSTCHECK: authority filter still in WHERE. Rolling back.'; end if;
end $post$;
notify pgrst, 'reload schema';
commit;

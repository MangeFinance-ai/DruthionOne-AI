-- Druthion One -- STAGE 4f of the admin.app_user decommissioning: the user-creation-request workflow on Auth UUIDs and canonical employees. (docs/APP-USER-DECOMMISSION-PLAN.md)
--   fn_submit_user_creation_request / fn_submit_user_creation_request_with_assignments: NEW overloads taking p_manager_auth_user_id uuid.
--   fn_approve_user_creation_request / fn_reject_user_creation_request / fn_user_creation_request_record_status_history: rewritten in place (UUID actor only).
--   fn_provision_employee_from_request(request, auth_user_id): REPLACES fn_provision_app_user_from_request. It creates (or links) the canonical wfo.wfo_employee, the UUID
--   membership and the roles -- it creates NO app_user. A person provisioned this way also receives the EMPLOYEE role when wfo.fn_default_employee_role says Workforce Ops is
--   provisioned and EMPLOYEE is enabled for the organization. The request's requested_start_date becomes the employee's hire_date (NULL stays NULL).
--   wfo.fn_default_employee_role(organization): the single definition of "who gets the EMPLOYEE persona by default" (never enables anything itself).
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_assign_access(uuid[],bigint[],bigint)') is null then raise exception '20261007180000 requires migration 20261007140000. Nothing was changed.'; end if;
end $pre$;

create or replace function wfo.fn_default_employee_role(p_organization_id bigint)
returns bigint language sql stable security definer set search_path = admin, wfo, pg_temp as $$
  -- The least-privilege EMPLOYEE role id, ONLY when it is a published global template (org_assignable) carrying role_application WFO, Workforce Ops is effectively
  -- provisioned to the organization, and the organization has an ACTIVE enablement for it. Never enables anything itself; a deliberately disabled enablement yields NULL.
  select r.role_id
  from admin.role r
  join admin.role_application ra on ra.role_id = r.role_id and ra.status = true
  join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' and a.status = true
  where r.role_code = 'EMPLOYEE' and r.organization_id is null and r.status = true and r.org_assignable
    and admin.fn_effective_organization_application(p_organization_id, a.application_id)
    and exists (select 1 from admin.organization_role oro where oro.organization_id = p_organization_id and oro.role_id = r.role_id and oro.status = true)
  limit 1
$$;
revoke all on function wfo.fn_default_employee_role(bigint) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION admin.fn_submit_user_creation_request(p_requested_organization_id bigint, p_requested_application_id bigint, p_requested_role_id bigint, p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_auth_user_id uuid, p_requested_start_date date, p_requesting_employee_id uuid DEFAULT NULL::uuid)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_row admin.user_creation_request;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the caller.';
  end if;
  if p_requested_organization_id is null then raise exception 'Organization is required.'; end if;
  if not (
    admin.fn_can_access_organization(p_requested_organization_id)
    and admin.fn_has_interface_privilege_in_org(p_requested_organization_id, array['USER_CREATION_REQUESTS'], 'CREATE')
  ) then
    raise exception 'You do not have permission to submit user creation requests for this organization.';
  end if;
  if not exists (select 1 from admin.organization where organization_id = p_requested_organization_id and status = true) then
    raise exception 'The selected organization does not exist or is inactive.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' then raise exception 'First name is required.'; end if;
  if coalesce(btrim(p_last_name), '') = '' then raise exception 'Last name is required.'; end if;
  if coalesce(btrim(p_display_name), '') = '' then raise exception 'Display name is required.'; end if;
  if coalesce(btrim(p_personal_email), '') = '' then raise exception 'Personal email is required.'; end if;
  if p_requested_application_id is not null and not exists (
    select 1 from admin.organization_application
    where organization_id = p_requested_organization_id and application_id = p_requested_application_id and status = true
  ) then
    raise exception 'The selected application is not provisioned to the selected organization.';
  end if;
  if p_requested_role_id is not null and not exists (
    select 1 from admin.role
    where role_id = p_requested_role_id and status = true
      and (organization_id is null or organization_id = p_requested_organization_id)
      and (p_requested_application_id is null or application_id = p_requested_application_id)
  ) then
    raise exception 'The selected role does not belong to the selected organization and application.';
  end if;
  if p_manager_auth_user_id is not null and not (admin.fn_auth_account_usable(p_manager_auth_user_id)
      and exists (select 1 from admin.user_organization m where m.auth_user_id = p_manager_auth_user_id and m.organization_id = p_requested_organization_id and m.status = true)) then
    raise exception 'The selected manager was not found or is inactive.';
  end if;
  if exists (
    select 1 from admin.user_creation_request
    where lower(personal_email) = lower(btrim(p_personal_email))
      and status not in ('Rejected', 'Retired', 'Provisioned')
  ) then
    raise exception 'There is already an open user creation request for this email address.';
  end if;
  if p_requesting_employee_id is not null and not exists (
    select 1 from wfo.wfo_employee
    where employee_id = p_requesting_employee_id
      and organization_id = p_requested_organization_id
      and auth_user_id is null
  ) then
    raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
  end if;
  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    requested_start_date, requested_at, status,
    requesting_employee_id, requested_by_auth_user_id, manager_auth_user_id
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_requested_start_date, now(), 'Submitted',
    p_requesting_employee_id, auth.uid(), p_manager_auth_user_id
  )
  returning * into v_row;
  return v_row;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_submit_user_creation_request_with_assignments(p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_auth_user_id uuid, p_requested_start_date date, p_assignments jsonb)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_request admin.user_creation_request;
  v_assignment record;
  v_first_assignment record;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the caller.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' or coalesce(btrim(p_last_name), '') = ''
     or coalesce(btrim(p_display_name), '') = '' or coalesce(btrim(p_personal_email), '') = '' then
    raise exception 'First name, last name, display name, and personal email are required.';
  end if;
  if jsonb_typeof(p_assignments) <> 'array' or jsonb_array_length(p_assignments) = 0 then
    raise exception 'At least one organization/application/role assignment is required.';
  end if;
  select a.organization_id, a.application_id, a.role_id
    into v_first_assignment
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  limit 1;
  if v_first_assignment.organization_id is null or v_first_assignment.application_id is null or v_first_assignment.role_id is null then
    raise exception 'Every requested assignment must include an organization, application, and role.';
  end if;
  if exists (
    select 1
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
    group by a.organization_id, a.application_id, a.role_id
    having count(*) > 1
  ) then
    raise exception 'Duplicate organization/application/role assignments are not allowed.';
  end if;
  for v_assignment in
    select a.organization_id, a.application_id, a.role_id
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  loop
    if v_assignment.organization_id is null or v_assignment.application_id is null or v_assignment.role_id is null then
      raise exception 'Every requested assignment must include an organization, application, and role.';
    end if;
    if not exists (
      select 1 from admin.fn_authorized_organizations() s
      where s.organization_id = v_assignment.organization_id
    ) or not admin.fn_has_interface_privilege_in_org(v_assignment.organization_id, array['USER_CREATION_REQUESTS'], 'CREATE') then
      raise exception 'You do not have permission to submit a user creation request for the selected organization.';
    end if;
    if not admin.fn_effective_organization_application(v_assignment.organization_id, v_assignment.application_id) then
      raise exception 'The selected application is not effectively provisioned to the selected organization.';
    end if;
    if not exists (
      select 1 from admin.role r
      where r.role_id = v_assignment.role_id
        and r.status = true
        and r.role_code <> 'ADMIN'
        and (r.organization_id is null or r.organization_id = v_assignment.organization_id)
        and (r.application_id is null or r.application_id = v_assignment.application_id)
    ) then
      raise exception 'The selected role is not assignable in the selected organization and application.';
    end if;
  end loop;
  if p_manager_auth_user_id is not null and not exists (
    select 1
    from admin.user_organization m
    where m.auth_user_id = p_manager_auth_user_id
      and m.organization_id = v_first_assignment.organization_id
      and m.status = true
  ) then
    raise exception 'The selected manager is not active in the requested organization.';
  end if;
  if exists (
    select 1 from admin.user_creation_request r
    where r.requested_organization_id = v_first_assignment.organization_id
      and lower(btrim(r.personal_email)) = lower(btrim(p_personal_email))
      and r.status not in ('Rejected', 'Retired', 'Activated')
  ) then
    raise exception 'There is already an open user creation request for this email in the selected organization.';
  end if;
  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    requested_start_date, requested_at, status,
    requested_by_auth_user_id, manager_auth_user_id
  ) values (
    v_first_assignment.organization_id, v_first_assignment.application_id, v_first_assignment.role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_requested_start_date, now(), 'Submitted',
    auth.uid(), p_manager_auth_user_id
  ) returning * into v_request;
  insert into admin.user_creation_request_assignment (
    user_creation_request_id, organization_id, application_id, role_id, status
  )
  select v_request.user_creation_request_id, a.organization_id, a.application_id, a.role_id, true
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint);
  insert into admin.user_creation_request_status_history (
    user_creation_request_id, previous_status, next_status, changed_by_auth_user_id, changed_at
  ) values (
    v_request.user_creation_request_id, null, 'Submitted', auth.uid(), now()
  );
  return v_request;
end
$function$;

CREATE OR REPLACE FUNCTION admin.fn_approve_user_creation_request(p_request_id bigint)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may approve user creation requests.';
  end if;
  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Submitted' then
    raise exception 'Only a Submitted request can be approved (this one is %).', v_row.status;
  end if;
  update admin.user_creation_request
  set status = 'Approved', approved_by_auth_user_id = auth.uid(), approved_at = now()
  where user_creation_request_id = p_request_id
  returning * into v_row;
  return v_row;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may reject user creation requests.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'A rejection reason is required.'; end if;
  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status not in ('Submitted', 'Approved') then
    raise exception 'Only a Submitted or Approved request can be rejected (this one is %).', v_row.status;
  end if;
  update admin.user_creation_request
  set status = 'Rejected', rejected_by_auth_user_id = auth.uid(), rejection_reason = btrim(p_reason)
  where user_creation_request_id = p_request_id
  returning * into v_row;
  return v_row;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_user_creation_request_record_status_history()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
begin
  if new.status is distinct from old.status then
    insert into admin.user_creation_request_status_history (
      user_creation_request_id, previous_status, next_status, changed_by_auth_user_id, changed_at, reason
    ) values (
      new.user_creation_request_id,
      old.status,
      new.status,
      auth.uid(),
      now(),
      case when new.status = 'Rejected' then new.rejection_reason else null end
    );
  end if;
  return new;
end
$function$;

CREATE OR REPLACE FUNCTION admin.fn_provision_employee_from_request(p_request_id bigint, p_auth_user_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'auth', 'pg_temp'
AS $function$
declare
  v_caller   uuid := auth.uid();
  v_row      admin.user_creation_request;
  v_login    text;
  v_org      record;
  v_assign   jsonb;
  v_rows     integer;
  v_roles    integer := 0;
  v_emp      uuid;
  v_linked   boolean := false;
  v_persona  bigint;
  v_mail     text;
begin
  if v_caller is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision a user from a request.' using errcode = '42501';
  end if;
  if p_request_id is null or p_auth_user_id is null then
    raise exception 'A request and a login identity are required.' using errcode = '23514';
  end if;
  if not admin.fn_auth_account_usable(p_auth_user_id) then
    raise exception 'The login identity is missing or not usable.' using errcode = '23514';
  end if;
  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then
    raise exception 'User creation request % was not found.', p_request_id;
  end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;
  select lower(u.email) into v_login from auth.users u where u.id = p_auth_user_id;
  v_mail := coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email);

  -- 1. the canonical EMPLOYEE record: link the requesting employee, or create the new person
  if v_row.requesting_employee_id is not null then
    update wfo.wfo_employee set auth_user_id = p_auth_user_id
     where employee_id = v_row.requesting_employee_id and organization_id = v_row.requested_organization_id and auth_user_id is null;
    if not found then
      raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
    end if;
    v_emp := v_row.requesting_employee_id; v_linked := true;
  else
    if exists (select 1 from wfo.wfo_employee e where e.auth_user_id = p_auth_user_id and e.organization_id = v_row.requested_organization_id) then
      raise exception 'That login identity is already an employee of this organization.' using errcode = '23505';
    end if;
    insert into wfo.wfo_employee (organization_id, auth_user_id, first_name, last_name, preferred_name, work_email, work_phone, employment_type, employment_status, hire_date)
    values (v_row.requested_organization_id, p_auth_user_id, btrim(v_row.first_name), btrim(v_row.last_name),
            case when btrim(v_row.display_name) = btrim(v_row.first_name) || ' ' || btrim(v_row.last_name) then null else btrim(v_row.display_name) end,
            v_mail, nullif(btrim(coalesce(v_row.phone, '')), ''), 'employee', 'active', v_row.requested_start_date)
    returning employee_id into v_emp;
  end if;

  -- 2. membership(s) and roles, through the one assignment routine
  insert into admin.user_organization (auth_user_id, organization_id, is_primary, status)
  values (p_auth_user_id, v_row.requested_organization_id,
          not exists (select 1 from admin.user_organization x where x.auth_user_id = p_auth_user_id and x.status and x.is_primary), true)
  on conflict (organization_id, auth_user_id) do update set status = true;
  for v_org in
    select x.organization_id, x.role_id from (
      select s.organization_id, s.role_id from admin.user_creation_request_assignment s
       where s.user_creation_request_id = p_request_id and s.status = true
      union
      select v_row.requested_organization_id, v_row.requested_role_id where v_row.requested_role_id is not null
      union
      select v_row.requested_organization_id, wfo.fn_default_employee_role(v_row.requested_organization_id)
       where wfo.fn_default_employee_role(v_row.requested_organization_id) is not null
    ) x order by (x.organization_id <> v_row.requested_organization_id), x.organization_id, x.role_id
  loop
    if v_org.organization_id <> v_row.requested_organization_id then
      insert into admin.user_organization as uo (auth_user_id, organization_id, is_primary, status)
      values (p_auth_user_id, v_org.organization_id, false, true)
      on conflict (organization_id, auth_user_id) do update set status = true where uo.status is distinct from true;
    end if;
    v_assign := admin.fn_assign_access(array[p_auth_user_id], array[v_org.organization_id], v_org.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_caller, p_auth_user_id, v_org.organization_id, v_org.role_id, '{}', array[v_org.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org.organization_id and ur.role_id = v_org.role_id and ur.status = true) then
      raise exception 'A requested role could not be granted.';
    end if;
    v_roles := v_roles + 1;
  end loop;

  update admin.user_creation_request
     set status = 'Provisioned', provisioned_by_auth_user_id = v_caller, provisioned_at = now(), created_auth_user_id = p_auth_user_id
   where user_creation_request_id = p_request_id;
  return jsonb_build_object(
    'auth_user_id', p_auth_user_id,
    'employee_id', v_emp,
    'email', v_login,
    'organization_id', v_row.requested_organization_id,
    'roles_granted', v_roles,
    'employee_linked', v_linked
  );
end;
$function$;

do $post$
declare v_bad text;
begin
  select string_agg(x.sig, ', ') into v_bad from (values
    ('admin.fn_approve_user_creation_request(bigint)'), ('admin.fn_reject_user_creation_request(bigint,text)'), ('admin.fn_user_creation_request_record_status_history()'),
    ('admin.fn_provision_employee_from_request(bigint,uuid)')) x(sig)
  where (select p.prosrc from pg_proc p where p.oid = x.sig::regprocedure) ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id';
  if v_bad is not null then raise exception '20261007180000 post-condition failed: still referencing the legacy identity: %', v_bad; end if;
end $post$;
revoke all on function admin.fn_provision_employee_from_request(bigint, uuid) from public, anon;
grant execute on function admin.fn_provision_employee_from_request(bigint, uuid) to authenticated;
revoke all on function admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, uuid, date, uuid) from public, anon;
grant execute on function admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, uuid, date, uuid) to authenticated;
revoke all on function admin.fn_submit_user_creation_request_with_assignments(text, text, text, text, text, text, text, uuid, date, jsonb) from public, anon;
grant execute on function admin.fn_submit_user_creation_request_with_assignments(text, text, text, text, text, text, text, uuid, date, jsonb) to authenticated;
commit;
notify pgrst, 'reload schema';

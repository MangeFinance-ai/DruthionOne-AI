-- Druthion One -- STAGE 4g of the admin.app_user decommissioning: employee and organization PROVISIONING on Auth UUIDs. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
--   The sequence, in ONE transaction: Auth user (minted by the Edge Function, deleted by it if this fails) -> canonical wfo.wfo_employee (auth_user_id) -> UUID membership
--   (admin.user_organization) -> UUID roles (admin.fn_assign_access / wfo.fn_materialize_employee_role) -> effective-access verification. NO admin.app_user row is created.
--   * wfo.fn_provision_employee, admin.fn_complete_organization_setup: rewritten in place. A person given a login also receives EMPLOYEE when Workforce Ops is provisioned and
--     EMPLOYEE is enabled (wfo.fn_default_employee_role); the first organization administrator receives ORG_ADMIN, the provisioned application-administrator roles (ROOT has none --
--     default_admin_role_code is NULL, so DTS_CORE_ADMIN is never automatic) and EMPLOYEE when Workforce Ops is provisioned (enabled for the new organization at setup).
--   * ZERO-GRANT REFUSAL: wfo.fn_materialize_employee_role (and admin.fn_assign_access) refuse a role that would grant nothing in the organization.
--   * wfo.fn_create_employee_record: NEW overload (organization, auth_user_id, payload) -- no legacy app_user id.
--   * wfo.fn_materialize_employee_role, fn_employee_access, fn_grant_employee_role, fn_revoke_employee_role, fn_request_employee_login, fn_hire_employee (no login linking while hiring),
--     fn_complete_lifecycle_task, fn_publish_process_template, fn_review_employee_document, fn_update_my_profile_photo, fn_lifecycle_requirement_satisfied, fn_wfo_leave_request_guard:
--     rewritten in place onto auth_user_id / the UUID actor twins. Comment-only lines about the numeric-id plumbing are not carried over.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_provision_employee_from_request(bigint,uuid)') is null or to_regprocedure('wfo.fn_default_employee_role(bigint)') is null then
    raise exception '20261007190000 requires migration 20261007180000. Nothing was changed.';
  end if;
end $pre$;

CREATE OR REPLACE FUNCTION wfo.fn_create_employee_record(p_organization_id bigint, p_auth_user_id uuid, p_employee jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_id     uuid;
  v_state  text;
  v_type   text := coalesce(nullif(btrim(p_employee ->> 'employment_type'), ''), 'employee');
  v_status text := coalesce(nullif(btrim(p_employee ->> 'employment_status'), ''), 'active');
begin
  if p_organization_id is null or p_employee is null then
    raise exception 'An organization and employee details are required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'first_name'), '') = '' or coalesce(btrim(p_employee ->> 'last_name'), '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'work_email'), '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'hire_date'), '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;
  if nullif(btrim(coalesce(p_employee ->> 'work_location', '')), '') is not null then
    raise exception 'Work location text is retired: assign a work location record (work_location_id) instead.' using errcode = '23514';
  end if;
  if v_type not in ('employee', 'contractor', 'intern') then
    raise exception 'Unsupported employee type.' using errcode = '23514';
  end if;
  if v_status not in ('prospective', 'active', 'on_leave', 'on_notice', 'suspended') then
    raise exception 'Unsupported employment status for a new employee.' using errcode = '23514';
  end if;
  if p_auth_user_id is not null then
    select e.employee_id, e.employment_status into v_id, v_state
    from wfo.wfo_employee e
    where e.organization_id = p_organization_id and e.auth_user_id = p_auth_user_id
    order by (e.employment_status = 'terminated'), e.created_at desc
    limit 1;
    if v_id is not null then
      if v_state = 'terminated' then
        raise exception 'A terminated employee record already exists for this login in this organization.' using errcode = '23505';
      end if;
      return v_id;
    end if;
  end if;
  insert into wfo.wfo_employee (
    organization_id, auth_user_id, first_name, middle_name, last_name, preferred_name,
    work_email, work_phone, title, department_id, job_id, manager_employee_id,
    employment_type, employment_status, hire_date, work_location_id
  ) values (
    p_organization_id, p_auth_user_id,
    btrim(p_employee ->> 'first_name'), nullif(btrim(coalesce(p_employee ->> 'middle_name', '')), ''),
    btrim(p_employee ->> 'last_name'), nullif(btrim(coalesce(p_employee ->> 'preferred_name', '')), ''),
    btrim(p_employee ->> 'work_email'), nullif(btrim(coalesce(p_employee ->> 'work_phone', '')), ''),
    nullif(btrim(coalesce(p_employee ->> 'title', '')), ''),
    nullif(p_employee ->> 'department_id', '')::uuid, nullif(p_employee ->> 'job_id', '')::uuid,
    nullif(p_employee ->> 'manager_employee_id', '')::uuid,
    v_type, v_status, (p_employee ->> 'hire_date')::date,
    nullif(btrim(coalesce(p_employee ->> 'work_location_id', '')), '')::uuid
  ) returning employee_id into v_id;
  return v_id;
end;
$function$;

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
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_employee_access(p_employee_id uuid)
 RETURNS TABLE(application_id bigint, application_code text, application_name text, role_id bigint, role_code text, role_name text, role_scope text, can_change boolean)
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_auth uuid;
  v_can boolean;
begin
  if auth.uid() is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'READ') then
    raise exception 'You are not authorized to view application access in this organization.' using errcode = '42501';
  end if;
  select e.auth_user_id into v_auth from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org;
  if not found then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if v_auth is null then
    return;
  end if;
  v_can := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE')
       and admin.fn_can_reset_user_credentials(v_auth);
  return query
  select distinct a.application_id, a.application_code::text, a.application_name::text, r.role_id, r.role_code::text, r.role_name::text,
         case when r.organization_id is null then 'global' else 'company' end, coalesce(v_can, false)
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id
  join admin.application a on a.application_id = ur.application_id
  where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
  order by 3, 6;
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_grant_employee_role(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_caller uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_auth uuid;
  v_status text;
  v_before bigint[];
  v_after bigint[];
  v_assign jsonb;
  v_rows integer;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'You are not authorized to change application access in this organization.' using errcode = '42501';
  end if;
  select e.auth_user_id, e.employment_status into v_auth, v_status
  from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org for update;
  if not found then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if v_auth is null then
    raise exception 'That employee has no login; add one first.' using errcode = '23514';
  end if;
  if v_status = 'terminated' then
    raise exception 'A terminated employee''s access cannot be changed.' using errcode = '23514';
  end if;
  if v_auth = v_caller then
    raise exception 'You cannot change your own application access.' using errcode = '42501';
  end if;
  if not exists (select 1 from wfo.fn_assignable_roles() ar where ar.application_id = p_application_id and ar.role_id = p_role_id) then
    raise exception 'Role % cannot be assigned for application % in this organization.', p_role_id, p_application_id using errcode = '42501';
  end if;
  v_before := coalesce((select array_agg(distinct ur.role_id order by ur.role_id) from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true), '{}');
  v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, p_role_id);
  v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
  v_after := coalesce((select array_agg(distinct ur.role_id order by ur.role_id) from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true), '{}');
  if not (p_role_id = any(v_after)) then
    raise exception 'Role % could not be granted.', p_role_id;
  end if;
  if not wfo.fn_employee_access_within_caller_authority(v_auth, v_org) then
    raise exception 'Role % would make this login equal or exceed your own authority and cannot be granted.', p_role_id using errcode = '42501';
  end if;
  if v_rows > 0 then
    insert into admin.access_change_audit
      (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
    values ('ASSIGN', v_caller, v_auth, v_org, p_role_id, v_before, v_after, v_rows);
  end if;
  return jsonb_build_object('employee_id', p_employee_id, 'role_id', p_role_id, 'rows_created', v_rows, 'role_ids', to_jsonb(v_after));
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_revoke_employee_role(p_employee_id uuid, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_caller uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_auth uuid;
  v_result jsonb;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'You are not authorized to change application access in this organization.' using errcode = '42501';
  end if;
  select e.auth_user_id into v_auth from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org for update;
  if not found then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if v_auth is null then
    raise exception 'That employee has no login.' using errcode = '23514';
  end if;
  if not admin.fn_can_reset_user_credentials(v_auth) then
    raise exception 'You cannot change the access of this login: it equals or exceeds your own, or you may not manage users in this organization.' using errcode = '42501';
  end if;
  v_result := admin.fn_remove_access(v_auth, v_org, p_role_id);   -- audits itself
  return jsonb_build_object('employee_id', p_employee_id, 'role_id', p_role_id, 'rows_deactivated', coalesce((v_result ->> 'rows_deactivated')::integer, 0));
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_request_employee_login(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee wfo.wfo_employee%rowtype;
  v_request admin.user_creation_request;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'CREATE') then
    raise exception 'Not authorized to request a login for this employee.' using errcode = '42501';
  end if;
  select * into v_employee from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org;
  if not found then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if v_employee.auth_user_id is not null then
    raise exception 'This employee already has a linked login.' using errcode = '23514';
  end if;

  -- ⚠️ 20260930220000: FIXED A LATENT BUG FOUND WHILE ADDING THE EMPLOYEE-LINK PARAMETER BELOW.
  --    The previous version of this statement was `SELECT fn(...) INTO v_request;` (no FROM) --
  --    that form does not assign the returned composite into a matching record variable the way
  --    it looks like it should, and failed at runtime with "invalid input syntax for type bigint"
  --    the moment it actually ran (verified live, then fixed, before this migration shipped).
  --    `SELECT * INTO v_request FROM fn(...);` is the verified-working form.
  select * into v_request from admin.fn_submit_user_creation_request(
    v_org, p_application_id, p_role_id,
    v_employee.first_name, v_employee.last_name, trim(v_employee.first_name || ' ' || v_employee.last_name),
    coalesce(v_employee.work_email, ''), v_employee.work_email, v_employee.work_phone, null,
    null, v_employee.hire_date, p_employee_id
  );

  return v_request.user_creation_request_id;
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_hire_employee(p_payload jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_personal jsonb := p_payload -> 'personal';
  v_contact jsonb := p_payload -> 'contact';
  v_address jsonb := p_payload -> 'address';
  v_compensation jsonb := p_payload -> 'compensation';
begin
  if v_org is null then
    raise exception 'No active organization for this session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    raise exception 'Not authorized to create an employee in this organization.' using errcode = '42501';
  end if;
  if coalesce(p_payload ->> 'first_name', '') = '' or coalesce(p_payload ->> 'last_name', '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'work_email', '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'hire_date', '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;
  -- A login is never linked here: it is minted and attached through New Employee / Add Login (wfo.fn_provision_employee).
  if nullif(p_payload ->> 'auth_user_id', '') is not null then
    raise exception 'A login cannot be linked while hiring; use Add Login on the employee afterwards.' using errcode = '23514';
  end if;
  insert into wfo.wfo_employee (
    organization_id, first_name, middle_name, last_name, preferred_name, work_email, work_phone,
    title, department_id, job_id, manager_employee_id, employment_type, employment_status,
    hire_date, last_working_date, work_location, previous_employee_id
  ) values (
    v_org,
    p_payload ->> 'first_name', p_payload ->> 'middle_name', p_payload ->> 'last_name', p_payload ->> 'preferred_name',
    p_payload ->> 'work_email', p_payload ->> 'work_phone',
    p_payload ->> 'title',
    nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, nullif(p_payload ->> 'manager_employee_id', '')::uuid,
    coalesce(p_payload ->> 'employment_type', 'employee'), coalesce(p_payload ->> 'employee_status', 'active'),
    (p_payload ->> 'hire_date')::date, nullif(p_payload ->> 'last_working_date', '')::date, p_payload ->> 'work_location',
    nullif(p_payload ->> 'previous_employee_id', '')::uuid
  ) returning employee_id into v_employee_id;
  if nullif(p_payload ->> 'department_id', '') is not null or nullif(p_payload ->> 'job_id', '') is not null then
    insert into wfo.wfo_employee_job_history (organization_id, employee_id, department_id, job_id, effective_from, change_reason)
    values (v_org, v_employee_id, nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;
  if nullif(p_payload ->> 'manager_employee_id', '') is not null then
    insert into wfo.wfo_employee_manager_history (organization_id, employee_id, manager_employee_id, effective_from, change_reason)
    values (v_org, v_employee_id, (p_payload ->> 'manager_employee_id')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;
  if v_personal is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_PERSONAL']::text[], 'CREATE') then
    insert into wfo.wfo_employee_personal (organization_id, employee_id, date_of_birth, gender, marital_status, nationality, personal_email, personal_phone)
    values (v_org, v_employee_id, nullif(v_personal ->> 'date_of_birth', '')::date, v_personal ->> 'gender', v_personal ->> 'marital_status', v_personal ->> 'nationality', v_personal ->> 'personal_email', v_personal ->> 'personal_phone');
  end if;
  if v_contact is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary)
    values (v_org, v_employee_id, coalesce(v_contact ->> 'contact_type', 'phone'), coalesce(v_contact ->> 'contact_usage', 'personal'), v_contact ->> 'contact_value', true);
  end if;
  if v_address is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, address_line2, city_name, state_id, postal_code, country_id, is_primary)
    values (v_org, v_employee_id, coalesce(v_address ->> 'address_type', 'home'), v_address ->> 'address_line1', v_address ->> 'address_line2', v_address ->> 'city_name', nullif(v_address ->> 'state_id', '')::bigint, v_address ->> 'postal_code', nullif(v_address ->> 'country_id', '')::bigint, true);
  end if;
  if v_compensation is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE') then
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason)
    values (v_org, v_employee_id, coalesce(v_compensation ->> 'compensation_type', 'base_salary'), (v_compensation ->> 'amount')::numeric, coalesce(v_compensation ->> 'currency_code', 'USD'), (p_payload ->> 'hire_date')::date, 'hire');
  end if;
  return v_employee_id;
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_complete_lifecycle_task(p_lifecycle_task_id uuid, p_urgent_override_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id(); v_lt wfo.wfo_lifecycle_task; v_task wfo.wfo_task;
  v_proc wfo.wfo_employee_process; v_is_assignee boolean; v_override boolean := false;
begin
  select * into v_lt from wfo.wfo_lifecycle_task where lifecycle_task_id = p_lifecycle_task_id and organization_id = v_org;
  if not found then raise exception 'Task not found.' using errcode = 'P0002'; end if;
  select * into v_task from wfo.wfo_task where task_id = v_lt.wfo_task_id for update;
  select * into v_proc from wfo.wfo_employee_process where employee_process_id = v_lt.employee_process_id;
  v_is_assignee := v_task.assigned_employee_id is not null and v_task.assigned_employee_id = wfo.fn_current_employee_id();
  if not (v_is_assignee or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'UPDATE')) then
    raise exception 'Not authorized to complete this task.' using errcode = '42501';
  end if;
  if v_task.status in ('done','cancelled') then
    return jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'status', v_task.status, 'replayed', true);
  end if;
  if v_proc.process_status not in ('ACTIVE') then raise exception 'Journey is not active.' using errcode = '23514'; end if;

  -- Urgent security revocation may skip ordinary predecessors, never silently: authorized + reasoned.
  if v_lt.is_security_revocation and v_proc.is_urgent_revocation and p_urgent_override_reason is not null then
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_LIFECYCLE'], 'APPROVE') then
      raise exception 'Urgent override requires lifecycle APPROVE.' using errcode = '42501';
    end if;
    v_override := true;
  end if;

  if not v_override and exists (
    select 1 from wfo.wfo_lifecycle_task_dependency d join wfo.wfo_lifecycle_task p on p.lifecycle_task_id = d.depends_on_lifecycle_task_id
    join wfo.wfo_task t on t.task_id = p.wfo_task_id
    where d.lifecycle_task_id = v_lt.lifecycle_task_id
      and (t.status <> 'done' or (d.dependency_type = 'APPROVAL_REQUIRED' and not exists (
        select 1 from wfo.wfo_lifecycle_task_approval a where a.lifecycle_task_id = p.lifecycle_task_id and a.approval_status = 'APPROVED')))) then
    raise exception 'Dependencies are not satisfied.' using errcode = '23514';
  end if;
  if exists (select 1 from wfo.wfo_lifecycle_requirement r where r.lifecycle_task_id = v_lt.lifecycle_task_id
             and not wfo.fn_lifecycle_requirement_satisfied(r.lifecycle_requirement_id)) then
    raise exception 'Required evidence is missing, rejected, expired or unreviewed.' using errcode = '23514';
  end if;
  if v_lt.requires_approval and not exists (select 1 from wfo.wfo_lifecycle_task_approval a
      where a.lifecycle_task_id = v_lt.lifecycle_task_id and a.approval_status = 'APPROVED') then
    raise exception 'Approval is required before completion.' using errcode = '23514';
  end if;

  update wfo.wfo_lifecycle_task_evidence e set satisfied_completion = true
   from wfo.wfo_lifecycle_requirement r where r.lifecycle_requirement_id = e.lifecycle_requirement_id and r.lifecycle_task_id = v_lt.lifecycle_task_id;
  update wfo.wfo_task set status = 'done', completed_at = now(), completed_by_auth_user_id = auth.uid() where task_id = v_task.task_id;

  insert into wfo.wfo_integration_event (organization_id, employee_process_id, event_type, correlation_id, idempotency_key, payload)
  values (v_org, v_proc.employee_process_id, 'LIFECYCLE_TASK_COMPLETED', v_proc.correlation_id, 'complete:' || v_lt.lifecycle_task_id,
          jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'task_code', v_lt.task_code, 'urgent_override', v_override))
  on conflict (organization_id, idempotency_key) do nothing;
  -- The override reason goes to the audit trail, not the outbox payload (it may contain free text).
  if v_override then
    raise log 'wfo urgent override lifecycle_task=% by user=%', v_lt.lifecycle_task_id, auth.uid();
  end if;
  return jsonb_build_object('lifecycle_task_id', v_lt.lifecycle_task_id, 'status', 'done', 'urgent_override', v_override);
end $function$;

CREATE OR REPLACE FUNCTION wfo.fn_publish_process_template(p_process_template_id uuid, p_action text, p_make_default boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare v_org bigint := admin.fn_caller_organization_id(); v_t wfo.wfo_process_template;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_CFG_PROCESS_TEMPLATE'], 'APPROVE') then
    raise exception 'Not authorized to publish templates.' using errcode = '42501';
  end if;
  select * into v_t from wfo.wfo_process_template where process_template_id = p_process_template_id and organization_id = v_org for update;
  if not found then raise exception 'Template not found.' using errcode = 'P0002'; end if;
  perform set_config('wfo.publish_context', 'on', true);
  if p_action = 'PUBLISH' then
    if v_t.publication_status <> 'DRAFT' then raise exception 'Only drafts can be published.' using errcode = '23514'; end if;
    if not exists (select 1 from wfo.wfo_process_template_task where process_template_id = v_t.process_template_id and is_active) then
      raise exception 'A template needs at least one active task.' using errcode = '23514';
    end if;
    if exists (select 1 from wfo.wfo_process_template_requirement r where r.process_template_id = v_t.process_template_id
               and not exists (select 1 from wfo.wfo_process_template_requirement_type rt where rt.process_template_requirement_id = r.process_template_requirement_id)) then
      raise exception 'Every requirement needs at least one accepted document type.' using errcode = '23514';
    end if;
    if p_make_default then
      update wfo.wfo_process_template set is_default = false
       where organization_id = v_org and journey_type = v_t.journey_type and country_code = v_t.country_code
         and worker_type = v_t.worker_type and is_default and publication_status = 'PUBLISHED';
    end if;
    update wfo.wfo_process_template set publication_status = 'PUBLISHED', is_default = p_make_default,
      published_by_auth_user_id = auth.uid(), published_at = now() where process_template_id = v_t.process_template_id;
  elsif p_action = 'RETIRE' then
    update wfo.wfo_process_template set publication_status = 'RETIRED', is_default = false where process_template_id = v_t.process_template_id;
  else
    raise exception 'Unknown action.' using errcode = '22023';
  end if;
  perform set_config('wfo.publish_context', 'off', true);
  return jsonb_build_object('process_template_id', v_t.process_template_id, 'action', p_action);
end $function$;

CREATE OR REPLACE FUNCTION wfo.fn_review_employee_document(p_employee_document_id uuid, p_decision text, p_reason text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare v_org bigint := admin.fn_caller_organization_id(); v_doc wfo.wfo_employee_document;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_DOC_COMPLIANCE'], 'APPROVE') then
    raise exception 'Not authorized to review documents.' using errcode = '42501';
  end if;
  if p_decision not in ('UNDER_REVIEW','ACCEPTED','REJECTED') then raise exception 'Unknown decision.' using errcode = '22023'; end if;
  if p_decision = 'REJECTED' and btrim(coalesce(p_reason, '')) = '' then raise exception 'A rejection needs a reason.' using errcode = '23514'; end if;
  select * into v_doc from wfo.wfo_employee_document where employee_document_id = p_employee_document_id and organization_id = v_org for update;
  if not found then raise exception 'Document not found.' using errcode = 'P0002'; end if;
  -- Corrective pass: only evidence rows are reviewable, and only while undecided. A decided version is
  -- never re-decided; changed content arrives as a new version (02 supersedes the old one).
  if v_doc.document_type_id is null then raise exception 'Resumes are not reviewable evidence.' using errcode = '22023'; end if;
  if v_doc.review_status not in ('SUBMITTED','UNDER_REVIEW') then
    raise exception 'This version is already %; a new version must be submitted.', v_doc.review_status using errcode = '55000';
  end if;
  -- Reviewers do not review their own uploads.
  if v_doc.submitted_by_auth_user_id = auth.uid() then raise exception 'You cannot review your own submission.' using errcode = '42501'; end if;
  -- No session flag: the 02 guard trusts this function because it runs as its owner, not as a client role.
  update wfo.wfo_employee_document set review_status = p_decision,
    reviewed_by_auth_user_id = case when p_decision = 'UNDER_REVIEW' then null else auth.uid() end,
    reviewed_at = case when p_decision = 'UNDER_REVIEW' then null else now() end,
    rejection_reason = case when p_decision = 'REJECTED' then p_reason end
  where employee_document_id = v_doc.employee_document_id;
  return jsonb_build_object('employee_document_id', v_doc.employee_document_id, 'review_status', p_decision);
end $function$;

CREATE OR REPLACE FUNCTION wfo.fn_update_my_profile_photo(p_path text, p_updated_at timestamp with time zone DEFAULT now())
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_updated integer;
begin
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  update wfo.wfo_employee
  set profile_image_path = p_path,
      profile_image_updated_at = p_updated_at,
      updated_by_auth_user_id = auth.uid(),
      updated_at = now()
  where auth_user_id = auth.uid();
  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'No employee record is linked to the current session.';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_lifecycle_requirement_satisfied(p_lifecycle_requirement_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
  with r as (select * from wfo.wfo_lifecycle_requirement where lifecycle_requirement_id = p_lifecycle_requirement_id),
  ok as (
    select distinct d.document_type_id
    from r join wfo.wfo_lifecycle_task_evidence e on e.lifecycle_requirement_id = r.lifecycle_requirement_id
    join wfo.wfo_employee_document d on d.employee_document_id = e.employee_document_id
    where d.document_type_id = any(r.accepted_document_type_ids)
      and (d.expires_on is null or d.expires_on >= current_date)
      and d.review_status = case when r.requires_review then 'ACCEPTED' else d.review_status end
      and d.review_status not in ('REJECTED','EXPIRED','SUPERSEDED'))
  select case
    when r.requirement_level = 'OPTIONAL' or r.exception_approved_by_auth_user_id is not null then true
    when r.satisfaction_rule = 'ONE_OF' then (select count(*) from ok) >= 1
    when r.satisfaction_rule = 'ALL_OF' then (select count(*) from ok) >= cardinality(r.accepted_document_type_ids)
    else (select count(*) from ok) >= r.min_accepted end
  from r
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_leave_request_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'wfo', 'pg_temp'
AS $function$
begin
  if tg_op = 'INSERT' then
    if new.status is distinct from 'pending' then
      raise exception 'A leave request is created as pending.' using errcode = '23514';
    end if;
    new.revision_number := 1;
    new.submitted_at := now();
    return new;
  end if;
  if old.status in ('rejected', 'cancelled') then
    raise exception 'A % leave request is final.', old.status using errcode = '55000';
  end if;
  if (new.organization_id, new.employee_id, new.leave_type, new.leave_type_id, new.leave_policy_id, new.holiday_calendar_id,
      new.leave_year, new.start_date, new.end_date, new.days, new.reason, new.client_request_id, new.created_by_auth_user_id,
      new.submitted_at, new.created_at)
     is distinct from
     (old.organization_id, old.employee_id, old.leave_type, old.leave_type_id, old.leave_policy_id, old.holiday_calendar_id,
      old.leave_year, old.start_date, old.end_date, old.days, old.reason, old.client_request_id, old.created_by_auth_user_id,
      old.submitted_at, old.created_at) then
    raise exception 'A submitted leave request cannot be edited; cancel it and submit a new one.' using errcode = '23514';
  end if;
  if new.status is not distinct from old.status then
    raise exception 'Only a status transition may change a leave request.' using errcode = '23514';
  end if;
  if not ((old.status = 'pending' and new.status in ('approved', 'rejected', 'cancelled'))
          or (old.status = 'approved' and new.status = 'cancelled')) then
    raise exception 'Invalid leave request transition % -> %.', old.status, new.status using errcode = '55000';
  end if;
  if new.revision_number is distinct from old.revision_number + 1 then
    raise exception 'revision_number must advance by exactly one on a status change.' using errcode = '23514';
  end if;
  return new;
end $function$;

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
    if v_persona is not null and admin.fn_role_within_caller_authority(v_persona, v_org)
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
    if not admin.fn_role_within_caller_authority(v_entry.role_id, v_org) then
      raise exception 'Role % is beyond your own authority and cannot be granted.', v_entry.role_id using errcode = '42501';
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

CREATE OR REPLACE FUNCTION admin.fn_complete_organization_setup(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller     uuid := auth.uid();
  v_org_json   jsonb := p_payload -> 'organization';
  v_admin      jsonb := p_payload -> 'admin';
  v_employee   jsonb := p_payload -> 'admin' -> 'employee';
  v_parent     bigint := nullif(p_payload -> 'organization' ->> 'parent_organization_id', '')::bigint;
  v_provider   bigint := admin.fn_provider_organization_id();
  v_code       text := upper(btrim(coalesce(p_payload -> 'organization' ->> 'code', '')));
  v_auth       uuid := nullif(p_payload -> 'admin' ->> 'auth_user_id', '')::uuid;
  v_login      text := lower(btrim(coalesce(p_payload -> 'admin' ->> 'login_email', '')));
  v_root_app   bigint;
  v_apps       bigint[];
  v_app        bigint;
  v_org        bigint;
  v_resumed    boolean := false;
  v_created    jsonb;
  v_role       bigint;
  v_assign     jsonb;
  v_rows       integer;
  v_emp        uuid;
  v_emp_number text;
  v_apps_out   jsonb;
  v_persona    bigint;
begin
  if v_caller is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_auth_user_is_active(v_caller) then
    raise exception 'No active account was found for the current session.';
  end if;
  if not admin.fn_can_create_organization(v_parent) then
    raise exception 'You are not authorized to create an organization under that parent.' using errcode = '42501';
  end if;
  if v_code = '' or coalesce(btrim(v_org_json ->> 'name'), '') = '' then
    raise exception 'Organization code and name are required.' using errcode = '23514';
  end if;
  if v_auth is null or v_login = '' or coalesce(btrim(v_admin ->> 'display_name'), '') = '' then
    raise exception 'The administrator''s login identity, login email and display name are required.' using errcode = '23514';
  end if;
  if v_employee is null then
    raise exception 'The administrator''s employee details are required.' using errcode = '23514';
  end if;
  select a.application_id into v_root_app from admin.application a where a.application_code = 'ROOT' and a.status = true;
  if v_root_app is null then
    raise exception 'The Administration Hub application is missing or inactive.';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into v_apps
  from (
    select (jsonb_array_elements_text(coalesce(p_payload -> 'application_ids', '[]'::jsonb)))::bigint as x
    union
    select v_root_app
  ) t;
  if exists (select 1 from unnest(v_apps) a(id) where not exists (select 1 from admin.application ap where ap.application_id = a.id and ap.status = true)) then
    raise exception 'One or more selected applications are unknown or inactive.' using errcode = '23514';
  end if;
  if not exists (select 1 from auth.users u where u.id = v_auth and lower(u.email) = v_login and u.deleted_at is null) then
    raise exception 'The administrator''s login identity does not match the login email.';
  end if;
  select o.organization_id into v_org from admin.organization o where o.organization_code = v_code;
  if v_org is not null then
    if (select o.parent_organization_id from admin.organization o where o.organization_id = v_org) is distinct from coalesce(v_parent, v_provider)
       or not exists (
         select 1 from admin.user_role ur
         join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
         where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
       ) then
      raise exception 'Organization code % is already in use.', v_code;
    end if;
    v_resumed := true;
    foreach v_app in array v_apps loop
      perform admin.fn_ensure_organization_application(v_org, v_app);
    end loop;
  else
    if exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_auth) or exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_auth) then
      raise exception 'That login identity is already in use.' using errcode = '23505';
    end if;
    v_created := admin.fn_provision_organization(
      v_parent, v_code, btrim(v_org_json ->> 'name'),
      coalesce(nullif(btrim(v_org_json ->> 'type'), ''), 'OPERATING_ENTITY'),
      nullif(v_org_json ->> 'country_id', '')::bigint, nullif(v_org_json ->> 'state_id', '')::bigint,
      nullif(v_org_json ->> 'city_id', '')::bigint, nullif(btrim(coalesce(v_org_json ->> 'time_zone', '')), ''),
      nullif(btrim(coalesce(v_org_json ->> 'currency_code', '')), ''), nullif(btrim(coalesce(v_org_json ->> 'currency_symbol', '')), ''),
      v_apps
    );
    v_org := (v_created ->> 'organization_id')::bigint;
    if v_org is null then
      raise exception 'Organization creation did not return an organization_id.';
    end if;
  end if;
  insert into admin.user_organization (auth_user_id, organization_id, is_primary, status) values (v_auth, v_org, true, true)
  on conflict (organization_id, auth_user_id) do update set status = true;
  select r.role_id into v_role from admin.role r where r.role_code = 'ORG_ADMIN' and r.organization_id is null and r.status = true;
  if v_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;
  v_assign := admin.fn_assign_access(array[v_auth], array[v_org], v_role);
  v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
  if v_rows > 0 then
    insert into admin.access_change_audit
      (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
       previous_role_ids, resulting_role_ids, rows_created)
    values ('ASSIGN', v_caller, v_auth, v_org, v_role, '{}', array[v_role], v_rows);
  end if;
  if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_role and ur.status = true) then
    raise exception 'The Organization Administrator role could not be granted.';
  end if;
  foreach v_app in array v_apps loop
    perform admin.fn_grant_application_admin_access_core(v_org, v_app);
  end loop;
  v_emp := wfo.fn_create_employee_record(
    v_org, v_auth,
    v_employee || jsonb_build_object('work_email', coalesce(nullif(btrim(v_employee ->> 'work_email'), ''), v_login))
  );
  select e.employee_number into v_emp_number from wfo.wfo_employee e where e.employee_id = v_emp;

  -- 5b. THE EMPLOYEE PERSONA: the administrator is also an employee. When Workforce Ops is effectively provisioned to the new organization they hold the least-privilege
  --     EMPLOYEE role in addition to their administrator roles; EMPLOYEE is enabled for the organization here (the tenant's own opt-in made at setup, like a default
  --     administrator role) and materialized through the same assignment routine (which refuses a role that grants nothing).
  select r.role_id into v_persona
  from admin.role r join admin.role_application ra on ra.role_id = r.role_id and ra.status
  join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' and a.status
  where r.role_code = 'EMPLOYEE' and r.organization_id is null and r.status and r.org_assignable
    and admin.fn_effective_organization_application(v_org, a.application_id);
  if v_persona is not null then
    insert into admin.organization_role (organization_id, role_id, status)
    select v_org, v_persona, true where not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_persona);
    if exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_persona and oro.status) then
      v_assign := admin.fn_assign_access(array[v_auth], array[v_org], v_persona);
      v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
      if v_rows > 0 then
        insert into admin.access_change_audit (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
        values ('ASSIGN', v_caller, v_auth, v_org, v_persona, '{}', array[v_persona], v_rows);
      end if;
      if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_persona and ur.status = true) then
        raise exception 'The Employee role could not be granted to the administrator.';
      end if;
    end if;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'application_id', a.application_id, 'application_code', a.application_code,
           'application_name', a.application_name, 'route', a.route,
           'admin_role_code', a.default_admin_role_code,
           'admin_role_granted', case when a.default_admin_role_code is null then null else exists (
              select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
              where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
                and r.role_code = a.default_admin_role_code and r.organization_id is null) end
         ) order by a.display_order, a.application_id), '[]'::jsonb)
    into v_apps_out
  from admin.application a
  where a.application_id = any (v_apps);
  if exists (select 1 from jsonb_array_elements(v_apps_out) e where e ->> 'admin_role_granted' = 'false') then
    raise exception 'The administrator role for one or more selected applications could not be granted.';
  end if;
  return jsonb_build_object(
    'organization_id', v_org,
    'organization_code', v_code,
    'organization_name', (select o.organization_name from admin.organization o where o.organization_id = v_org),
    'parent_organization_id', (select o.parent_organization_id from admin.organization o where o.organization_id = v_org),
    'employee_id', v_emp,
    'employee_number', v_emp_number,
    'org_admin_role_id', v_role,
    'applications', v_apps_out,
    'resumed', v_resumed
  );
end;
$function$;

do $post$
declare v_bad text;
begin
  select string_agg(x.sig, ', ') into v_bad from (values
    ('wfo.fn_provision_employee(jsonb)'), ('admin.fn_complete_organization_setup(jsonb)'), ('wfo.fn_create_employee_record(bigint,uuid,jsonb)'), ('wfo.fn_materialize_employee_role(uuid,bigint,bigint)'),
    ('wfo.fn_employee_access(uuid)'), ('wfo.fn_grant_employee_role(uuid,bigint,bigint)'), ('wfo.fn_revoke_employee_role(uuid,bigint)'), ('wfo.fn_request_employee_login(uuid,bigint,bigint)'),
    ('wfo.fn_hire_employee(jsonb)'), ('wfo.fn_complete_lifecycle_task(uuid,text)'), ('wfo.fn_publish_process_template(uuid,text,boolean)'), ('wfo.fn_review_employee_document(uuid,text,text)'),
    ('wfo.fn_update_my_profile_photo(text,timestamp with time zone)'), ('wfo.fn_lifecycle_requirement_satisfied(uuid)'), ('wfo.fn_wfo_leave_request_guard()')) x(sig)
  where (select p.prosrc from pg_proc p where p.oid = x.sig::regprocedure) ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id|fn_create_login_profile';
  if v_bad is not null then raise exception '20261007190000 post-condition failed: still referencing the legacy identity: %', v_bad; end if;
end $post$;
revoke all on function wfo.fn_create_employee_record(bigint, uuid, jsonb) from public, anon, authenticated;
commit;
notify pgrst, 'reload schema';

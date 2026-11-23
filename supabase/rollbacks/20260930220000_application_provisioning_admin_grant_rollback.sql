-- Rollback for 20260930220000_application_provisioning_admin_grant.sql

begin;

-- PART C: drop the diagnostics routine.
drop function if exists admin.fn_provisioning_diagnostics(bigint);

-- PART B.4: restore wfo.fn_request_employee_login to its pre-migration body (3 args, unchanged
-- signature, and the pre-existing composite-into-bigint statement it had before this migration).
create or replace function wfo.fn_request_employee_login(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
 returns bigint
 language plpgsql
 security definer
 set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee wfo.wfo_employee%rowtype;
  v_request_id bigint;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'CREATE') then
    raise exception 'Not authorized to request a login for this employee.' using errcode = '42501';
  end if;
  select * into v_employee from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org;
  if not found then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if v_employee.app_user_id is not null then
    raise exception 'This employee already has a linked login.' using errcode = '23514';
  end if;

  select admin.fn_submit_user_creation_request(
    v_org, p_application_id, p_role_id,
    v_employee.first_name, v_employee.last_name, trim(v_employee.first_name || ' ' || v_employee.last_name),
    coalesce(v_employee.work_email, ''), v_employee.work_email, v_employee.work_phone, null,
    null, v_employee.hire_date
  ) into v_request_id;

  return v_request_id;
end;
$function$;

-- PART B.3: restore admin.fn_provision_app_user_from_request without the employee back-fill.
create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
  v_login_email text;
  v_new_user_id bigint;
  v_sequence text;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login_email := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));

  if exists (select 1 from admin.app_user where lower(email) = v_login_email) then
    raise exception 'An app user with this email already exists.';
  end if;

  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_new_user_id := nextval(v_sequence);

  insert into admin.app_user (user_id, organization_id, email, display_name, first_name, last_name, status, user_code)
  overriding system value
  values (v_new_user_id, v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true, 'USR' || lpad(v_new_user_id::text, 6, '0'));

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$function$;

-- PART B.2: drop the 13-arg overload and restore the original 12-arg function + grant.
drop function if exists admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date, uuid);

create or replace function admin.fn_submit_user_creation_request(p_requested_organization_id bigint, p_requested_application_id bigint, p_requested_role_id bigint, p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_user_id bigint, p_requested_start_date date)
 returns admin.user_creation_request
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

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

  if p_manager_user_id is not null and not exists (select 1 from admin.app_user where user_id = p_manager_user_id and status = true) then
    raise exception 'The selected manager was not found or is inactive.';
  end if;

  if exists (
    select 1 from admin.user_creation_request
    where lower(personal_email) = lower(btrim(p_personal_email))
      and status not in ('Rejected', 'Retired', 'Provisioned')
  ) then
    raise exception 'There is already an open user creation request for this email address.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted'
  )
  returning * into v_row;

  return v_row;
end;
$function$;

grant execute on function admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date) to authenticated;

-- PART B.1: drop the soft reference column.
alter table admin.user_creation_request drop column if exists requesting_employee_id;

-- PART A.4: restore fn_onboard_organization and fn_provision_organization to their pre-migration
-- bodies (no v_app_id / second grant pass / core-routine call).
create or replace function admin.fn_onboard_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text DEFAULT 'OPERATING_ENTITY'::text, p_country_id bigint DEFAULT NULL::bigint, p_state_id bigint DEFAULT NULL::bigint, p_city_id bigint DEFAULT NULL::bigint, p_time_zone text DEFAULT NULL::text, p_currency_code text DEFAULT NULL::text, p_currency_symbol text DEFAULT NULL::text, p_application_ids bigint[] DEFAULT '{}'::bigint[], p_admin_auth_user_id uuid DEFAULT NULL::uuid, p_admin_email text DEFAULT NULL::text, p_admin_display_name text DEFAULT NULL::text, p_admin_first_name text DEFAULT NULL::text, p_admin_last_name text DEFAULT NULL::text, p_admin_phone text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
DECLARE
    v_actor_id        bigint;
    v_org             jsonb;
    v_new_org_id      bigint;
    v_org_admin_role  bigint;
    v_new_user_id     bigint;
    v_user_code       text;
    v_email           text := lower(btrim(coalesce(p_admin_email, '')));
    v_assigned        jsonb := '{}'::jsonb;
    v_audit_id        bigint;
BEGIN
    v_actor_id := admin.fn_caller_user_id();
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'No active app user found for the current session.';
    END IF;

    IF p_admin_auth_user_id IS NULL THEN
        RAISE EXCEPTION 'A login identity is required. The Auth user must be created before this routine is called.';
    END IF;
    IF v_email = '' THEN
        RAISE EXCEPTION 'An administrator email address is required.';
    END IF;
    IF p_admin_display_name IS NULL OR btrim(p_admin_display_name) = '' THEN
        RAISE EXCEPTION 'An administrator display name is required.';
    END IF;

    IF EXISTS (SELECT 1 FROM admin.app_user WHERE lower(email) = v_email) THEN
        RAISE EXCEPTION 'An app user with the email % already exists.', v_email;
    END IF;
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE auth_user_id = p_admin_auth_user_id) THEN
        RAISE EXCEPTION 'That login identity is already linked to an app user.';
    END IF;

    v_org := admin.fn_provision_organization(
        p_parent_organization_id, p_organization_code, p_organization_name, p_organization_type,
        p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol,
        p_application_ids
    );
    v_new_org_id     := (v_org ->> 'organization_id')::bigint;
    v_org_admin_role := (v_org ->> 'org_admin_role_id')::bigint;

    IF v_new_org_id IS NULL THEN
        RAISE EXCEPTION 'Organization creation did not return an organization_id.';
    END IF;
    IF v_org_admin_role IS NULL THEN
        RAISE EXCEPTION 'The global ORG_ADMIN template is missing or inactive.';
    END IF;

    v_new_user_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
    v_user_code   := 'USR' || lpad(v_new_user_id::text, 6, '0');

    INSERT INTO admin.app_user (
        user_id, user_code, auth_user_id, organization_id,
        email, display_name, first_name, last_name, phone,
        status, account_state, created_by_user_id, activated_at
    ) VALUES (
        v_new_user_id, v_user_code, p_admin_auth_user_id, v_new_org_id,
        v_email, btrim(p_admin_display_name),
        nullif(btrim(coalesce(p_admin_first_name, '')), ''), nullif(btrim(coalesce(p_admin_last_name, '')), ''),
        nullif(btrim(coalesce(p_admin_phone, '')), ''),
        true, 'ACTIVE', v_actor_id, now()
    );

    INSERT INTO admin.user_organization (user_id, organization_id, status, is_primary)
    VALUES (v_new_user_id, v_new_org_id, true, true);

    v_assigned := admin.fn_assign_access(ARRAY[v_new_user_id], ARRAY[v_new_org_id], v_org_admin_role);

    INSERT INTO admin.access_change_audit
        (action, actor_user_id, target_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
    VALUES
        ('ASSIGN', v_actor_id, v_new_user_id, v_new_org_id, v_org_admin_role,
         '{}', ARRAY[v_org_admin_role], coalesce((v_assigned ->> 'rows_created')::int, 0))
    RETURNING access_change_audit_id INTO v_audit_id;

    RETURN v_org || jsonb_build_object(
        'admin_user_id',   v_new_user_id,
        'admin_user_code', v_user_code,
        'admin_role_id',   v_org_admin_role,
        'access',          v_assigned,
        'audit_reference', v_audit_id
    );
END;
$function$;

create or replace function admin.fn_provision_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text default 'OPERATING_ENTITY'::text, p_country_id bigint default null::bigint, p_state_id bigint default null::bigint, p_city_id bigint default null::bigint, p_time_zone text default null::text, p_currency_code text default null::text, p_currency_symbol text default null::text, p_application_ids bigint[] default '{}'::bigint[])
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_provider        bigint;
  v_parent          bigint;
  v_created         jsonb;
  v_new_org_id      bigint;
  v_org_admin_role  bigint;
  v_app_id          bigint;
  v_rejected        bigint[] := '{}';
  v_provisioned     integer := 0;
begin
  v_provider := admin.fn_provider_organization_id();
  if v_provider is null then
    raise exception 'No canonical provider organization is configured.';
  end if;

  if not admin.fn_can_create_organization(p_parent_organization_id) then
    raise exception 'You are not authorized to create an organization under that parent.';
  end if;

  v_parent := coalesce(p_parent_organization_id, v_provider);

  if not exists (select 1 from admin.organization where organization_id = v_parent and status = true) then
    raise exception 'Parent organization % is unknown or inactive.', v_parent;
  end if;

  if v_parent = v_provider then
    v_created := admin.fn_provider_create_organization(
      p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  else
    v_created := admin.fn_create_descendant_organization(
      v_parent, p_organization_code, p_organization_name, p_organization_type,
      p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol
    );
  end if;

  v_new_org_id := (v_created ->> 'organization_id')::bigint;
  if v_new_org_id is null then
    raise exception 'Organization creation did not return an organization_id.';
  end if;

  if p_application_ids is not null and array_length(p_application_ids, 1) is not null then
    select array_agg(distinct a)
    into v_rejected
    from unnest(p_application_ids) as x(a)
    where not admin.fn_effective_organization_application(v_parent, a);

    if v_rejected is not null and array_length(v_rejected, 1) is not null then
      raise exception 'The parent organization is not entitled to one or more of the requested applications.'
        using detail = jsonb_build_object('rejected_application_ids', v_rejected)::text;
    end if;

    foreach v_app_id in array p_application_ids
    loop
      update admin.organization_application
      set status = true, updated_at = now()
      where organization_id = v_new_org_id and application_id = v_app_id;

      if not found then
        insert into admin.organization_application (organization_id, application_id, status, provisioned_at)
        values (v_new_org_id, v_app_id, true, now());
      end if;
      v_provisioned := v_provisioned + 1;
    end loop;
  end if;

  select role_id into v_org_admin_role
  from admin.role where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;

  insert into admin.organization_role (organization_id, role_id, status)
  select v_new_org_id, v_org_admin_role, true
  where not exists (
    select 1 from admin.organization_role
    where organization_id = v_new_org_id and role_id = v_org_admin_role
  );

  insert into admin.role_application (role_id, application_id, status)
  select v_org_admin_role, a.application_id, true
  from (select 2::bigint as application_id union select unnest(coalesce(p_application_ids, '{}'))) a
  where a.application_id is not null
    and not exists (
      select 1 from admin.role_application ra
      where ra.role_id = v_org_admin_role and ra.application_id = a.application_id
    );

  return v_created
    || jsonb_build_object(
         'applications_provisioned', v_provisioned,
         'org_admin_role_id', v_org_admin_role
       );
end;
$function$;

-- PART A.3: drop the new grant routines.
drop function if exists admin.fn_grant_application_admin_access(bigint, bigint);
drop function if exists admin.fn_grant_application_admin_access_core(bigint, bigint);

-- PART A.2: drop the seeded role/application/interface-privilege rows for the four templates.
delete from admin.role_interface_privilege
where role_id in (select role_id from admin.role where role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'DRUTHIAI_ADMIN', 'DTS_CORE_ADMIN') and organization_id is null);

delete from admin.role_application
where role_id in (select role_id from admin.role where role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'DRUTHIAI_ADMIN', 'DTS_CORE_ADMIN') and organization_id is null);

delete from admin.organization_role
where role_id in (select role_id from admin.role where role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'DRUTHIAI_ADMIN', 'DTS_CORE_ADMIN') and organization_id is null);

delete from admin.role
where role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'DRUTHIAI_ADMIN', 'DTS_CORE_ADMIN') and organization_id is null;

-- PART A.1: drop the column.
alter table admin.application drop column if exists default_admin_role_code;

commit;

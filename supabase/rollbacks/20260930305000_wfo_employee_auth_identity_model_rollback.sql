-- Rollback for 20260930305000_wfo_employee_auth_identity_model.sql.
--
-- WHAT THIS REVERSES
--   * the nine functions go back to their pre-305000 bodies, VERBATIM (md5-guarded: a function changed since is refused, not overwritten);
--   * the eight policies that were rewritten are ALTERed back to their 20260930110000 legacy expressions, and the storage policies to theirs (`public`, keyed by the
--     numeric id) -- ALTER, never DROP, so there is no window without protection;
--   * the policies this migration ADDED (personal / certification / document self-select, certification self-insert / update) are dropped, with the helper function
--     wfo.fn_is_own_employee_record;
--   * the app_user_id read-only trigger and its function, and wfo.fn_backfill_employee_auth_user_id, are dropped.
--
-- NOT REVERSED -- read before relying on this file:
--   L1. THE auth_user_id VALUES THE BACKFILL WROTE STAY, and so do the column, its foreign key and the partial unique index: they are data and schema that 230000
--       created or would create, and removing them would discard links, not undo a change. (The pre-305000 policies and functions do not read them.)
--   L2. THE RETIRED FUNCTIONS COME BACK -- wfo.fn_hire_employee, fn_link_employee_login, fn_eligible_app_users_for_employee, fn_request_employee_login -- with their
--       legacy behaviour, and their PUBLIC / anon EXECUTE is NOT restored: the explicit revoke stays (it was a hygiene fix, not a behaviour change).
--   L3. AFTER THIS ROLLBACK a new employee can again be given a legacy app_user_id by those functions; the read-only guard is gone.
--   L4. THE LEGACY POLICIES AND FUNCTIONS CALL admin.fn_caller_user_id(), which needs the legacy profile table under the name admin.app_user.
--
-- Safe to run when the migration was never applied: every guard accepts either body; every DROP is IF EXISTS.

begin;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb) does not exist.'; end if;
  if v_md5 <> 'b33b92f333dc83b4a78e6fe6c6785f18' and v_md5 <> 'a1ca0b952f1d563d2069915aff1ef16d' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_create_employee_record has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_provision_employee(jsonb) does not exist.'; end if;
  if v_md5 <> 'cb3b0a2895116216f83159435c6bac20'
     and v_md5 <> '7cd9319e4fb55bd5abb633658b9adc53'
     and v_md5 <> '1955c3209c35671a0dcb05b9a7f9845e'
     and v_md5 <> '7700db00fef18c5dae87b1a976e5c4b1'
     and v_md5 <> 'c0f73eef2cb385de850ab2bd5b9c6d4e' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_provision_employee has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_provision_app_user_from_request(bigint,uuid)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: admin.fn_provision_app_user_from_request(bigint,uuid) does not exist.'; end if;
  if v_md5 <> 'a9855d2509584abdeae7eaf0131ddf19' and v_md5 <> '9fd5f155370af2663c35e45dfdef439b' then
    raise exception 'Rollback guard 20260930305000: admin.fn_provision_app_user_from_request has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_update_my_profile_photo(text,timestamptz)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_update_my_profile_photo(text,timestamptz) does not exist.'; end if;
  if v_md5 <> '5b35e76044d9695df86c6b8d316d8efd' and v_md5 <> '7cc8a4e27e5e5b69b203652d11966500' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_update_my_profile_photo has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_current_employee_id()');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_current_employee_id() does not exist.'; end if;
  if v_md5 <> '22f0918a8d8eff185ee7731a542aa23a' and v_md5 <> '22f0918a8d8eff185ee7731a542aa23a' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_current_employee_id has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_hire_employee(jsonb)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_hire_employee(jsonb) does not exist.'; end if;
  if v_md5 <> '9a92a555e6af82b6290fab78d2e8086e' and v_md5 <> '1616cdc3443de4c1f76ff465f0aff62f' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_hire_employee has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_link_employee_login(uuid,bigint)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_link_employee_login(uuid,bigint) does not exist.'; end if;
  if v_md5 <> '5027f1a877f02c5941c3e6da3c942c30' and v_md5 <> '78499a12a84532f532db9ab7f0e1adc8' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_link_employee_login has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_eligible_app_users_for_employee(text)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_eligible_app_users_for_employee(text) does not exist.'; end if;
  if v_md5 <> '22e6a359c19bb199ec7d987ddf030975' and v_md5 <> '747c555fa60a210344088d24cc4c56d0' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_eligible_app_users_for_employee has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_request_employee_login(uuid,bigint,bigint)');
  if v_md5 is null then raise exception 'Rollback guard 20260930305000: wfo.fn_request_employee_login(uuid,bigint,bigint) does not exist.'; end if;
  if v_md5 <> 'c877f8a20c6a1e5260e0d8de5b220dd2' and v_md5 <> '0ebe8b0aa3fa33358a63b7d85ca7f293' then
    raise exception 'Rollback guard 20260930305000: wfo.fn_request_employee_login has been changed (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ---- the nine functions, pre-305000 bodies verbatim
-- wfo.fn_create_employee_record
create or replace function wfo.fn_create_employee_record(
  p_organization_id bigint,
  p_auth_user_id uuid,
  p_app_user_id bigint,
  p_employee jsonb
)
returns uuid
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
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
    organization_id, app_user_id, auth_user_id, first_name, middle_name, last_name, preferred_name,
    work_email, work_phone, title, department_id, job_id, manager_employee_id,
    employment_type, employment_status, hire_date, work_location_id
  ) values (
    p_organization_id, p_app_user_id, p_auth_user_id,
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

-- wfo.fn_provision_employee
create or replace function wfo.fn_provision_employee(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_caller   uuid := auth.uid();
  v_org      bigint := admin.fn_caller_organization_id();
  v_emp_json jsonb := p_payload -> 'employee';
  v_mode     text := coalesce(nullif(btrim(p_payload -> 'login' ->> 'mode'), ''), 'none');
  v_auth     uuid := nullif(p_payload -> 'login' ->> 'auth_user_id', '')::uuid;
  v_login    text := lower(btrim(coalesce(p_payload -> 'login' ->> 'login_email', '')));
  v_access   jsonb := coalesce(p_payload -> 'access', '[]'::jsonb);
  v_entry    record;
  v_profile  bigint;
  v_emp      uuid;
  v_emp_no   text;
  v_assign   jsonb;
  v_rows     integer;
  v_granted  integer := 0;
  v_actor    bigint;
  v_display  text;
  v_req      text := nullif(btrim(p_payload -> 'login' ->> 'request_id'), '');
  v_emp_id   uuid := nullif(p_payload ->> 'employee_id', '')::uuid;
  v_found    record;
  v_client   uuid := nullif(p_payload ->> 'client_request_id', '')::uuid;
  v_replay   record;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if v_mode not in ('none', 'new', 'existing', 'add') then
    raise exception 'Unsupported login mode.' using errcode = '23514';
  end if;
  if not wfo.fn_can_provision_employee(v_mode <> 'none') then
    raise exception 'Not authorized to create an employee%.', case when v_mode <> 'none' then ' with an application login' else '' end
      using errcode = '42501';
  end if;
  -- IDEMPOTENCY (300000): the browser sends one client_request_id per submission attempt. A REPLAY of a request that already created an
  -- employee returns that employee ('none') or is refused ('new': the Edge Function has just minted an account and deletes it) -- never a duplicate.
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
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  -- ── ORGANIZATION ISOLATION, checked BEFORE anything is written ──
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

  -- ── LOGIN ──
  if v_mode = 'new' then
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    -- PROVENANCE (270000): only an Auth user the provision-employee Edge Function minted for THIS call, for THIS caller,
    -- moments ago and still unlinked. A crafted call cannot adopt an arbitrary existing Auth user.
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_emp_json ->> 'preferred_name', '')), ''), btrim(coalesce(v_emp_json ->> 'first_name', '') || ' ' || coalesce(v_emp_json ->> 'last_name', '')));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_emp_json ->> 'work_email', v_emp_json ->> 'work_email',
      v_display, v_emp_json ->> 'first_name', v_emp_json ->> 'last_name', v_emp_json ->> 'work_phone', 'ACTIVE'
    );
  elsif v_mode = 'add' then
    -- Add Login: the employee record is PRESERVED (locked, never duplicated) and the freshly minted identity is linked to
    -- it. The employee must belong to the caller's ACTIVE organization, have no login yet and not be terminated.
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    select e.employee_id, e.auth_user_id, e.app_user_id, e.employment_status, e.first_name, e.last_name, e.preferred_name, e.work_email, e.work_phone
      into v_found
    from wfo.wfo_employee e
    where e.employee_id = v_emp_id and e.organization_id = v_org
    for update;
    if not found then
      raise exception 'Employee not found in this organization.' using errcode = 'P0002';
    end if;
    if v_found.auth_user_id is not null or v_found.app_user_id is not null then
      raise exception 'That employee already has a login.' using errcode = '23505';
    end if;
    if v_found.employment_status = 'terminated' then
      raise exception 'A terminated employee cannot be given a login.' using errcode = '23514';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_found.preferred_name, '')), ''), btrim(v_found.first_name || ' ' || v_found.last_name));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_found.work_email, v_found.work_email,
      v_display, v_found.first_name, v_found.last_name, v_found.work_phone, 'ACTIVE'
    );
  elsif v_mode = 'existing' then
    -- Conversion: the login already exists. It must be an ACTIVE member of THIS organization, and must not
    -- already be an employee here. Nothing is created in Auth and no second identity can result.
    if not exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_auth and uo.organization_id = v_org and uo.status = true)
       or not admin.fn_auth_user_is_active(v_auth) then
      raise exception 'That user is not an active member of this organization.' using errcode = '42501';
    end if;
    if exists (select 1 from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id = v_auth) then
      raise exception 'That user is already an employee of this organization.' using errcode = '23505';
    end if;
    v_profile := admin.fn_legacy_user_id_for(v_auth);
    if v_profile is null then
      raise exception 'That login has no profile record and cannot be converted.' using errcode = '23514';
    end if;
  end if;

  -- ── EMPLOYEE ──
  if v_mode = 'add' then
    update wfo.wfo_employee set auth_user_id = v_auth, app_user_id = v_profile where employee_id = v_emp_id and organization_id = v_org;
    v_emp := v_emp_id;
  else
    v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end,
                                            case when v_mode = 'none' then null else v_profile end, v_emp_json);
    -- 300000: personal information, contacts and addresses, in the SAME transaction (a refusal rolls the employee back with them)
    perform wfo.fn_write_employee_profile(v_org, v_emp, p_payload);
    if v_client is not null then
      update wfo.wfo_employee set creation_request_id = v_client where employee_id = v_emp and organization_id = v_org;
    end if;
  end if;
  select e.employee_number into v_emp_no from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── ROLES, through the one materialization routine; every requested role must actually exist afterwards ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e order by 1, 2
  loop
    v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_actor, v_profile, v_caller, v_auth, v_org, v_entry.role_id, '{}', array[v_entry.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_entry.role_id and ur.status = true) then
      raise exception 'Role % could not be granted for application %.', v_entry.role_id, v_entry.application_id;
    end if;
    v_granted := v_granted + 1;
  end loop;

  -- ── THE CREATOR'S PASSWORD IS ALREADY SET (270000) -- so its authority is decided HERE, in the transaction ──
  -- The Edge Function created the account WITH the creator-typed password. The strict-dominance rule (240000: a creator must
  -- hold strictly more than the person they are creating, or they could sign in as them) is evaluated against the access
  -- just granted; a refusal raises, the whole transaction rolls back, and the Edge Function deletes the account it created.
  if v_mode in ('new', 'add') then
    if not wfo.fn_can_provision_employee_login(v_auth, v_org) then
      raise exception 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' using errcode = '42501';
    end if;
    insert into admin.user_activation_event (app_user_id, event_type, metadata)
    values (v_profile, 'PASSWORD_SET_BY_ADMIN', jsonb_build_object(
      'actor_user_id', v_actor, 'actor_auth_user_id', v_caller, 'must_change_password', true, 'via', 'provision-employee', 'request_id', v_req));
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

-- admin.fn_provision_app_user_from_request
create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint, p_auth_user_id uuid)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller   uuid := auth.uid();
  v_actor    bigint;
  v_row      admin.user_creation_request;
  v_login    text;
  v_user     bigint;
  v_org      record;
  v_assign   jsonb;
  v_rows     integer;
  v_roles    integer := 0;
  v_linked   boolean := false;
begin
  if v_caller is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.' using errcode = '42501';
  end if;
  if p_request_id is null or p_auth_user_id is null then
    raise exception 'A request and a login identity are required.' using errcode = '23514';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then
    raise exception 'User creation request % was not found.', p_request_id;
  end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));
  if exists (select 1 from admin.app_user au where au.auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
  end if;

  -- 1 + 2: profile WITH its Auth UUID, and the ACTIVE PRIMARY membership -- one helper, one place. The helper
  --        also proves the Auth user exists, is active, and carries THIS request's login email.
  v_user := admin.fn_create_login_profile(
    p_auth_user_id, v_row.requested_organization_id, v_login, v_row.personal_email, v_row.work_email,
    v_row.display_name, v_row.first_name, v_row.last_name, v_row.phone, 'PENDING_ACTIVATION'
  );

  -- 3: roles. The request's assignments (organization + role pairs); a request without assignment rows falls
  --    back to its single requested role. Further organizations need a (non-primary) membership first.
  for v_org in
    select x.organization_id, x.role_id from (
      select s.organization_id, s.role_id from admin.user_creation_request_assignment s
       where s.user_creation_request_id = p_request_id and s.status = true
      union
      select v_row.requested_organization_id, v_row.requested_role_id where v_row.requested_role_id is not null
    ) x order by (x.organization_id <> v_row.requested_organization_id), x.organization_id, x.role_id
  loop
    if v_org.organization_id <> v_row.requested_organization_id then
      insert into admin.user_organization as uo (user_id, auth_user_id, organization_id, is_primary, status)
      values (v_user, p_auth_user_id, v_org.organization_id, false, true)
      on conflict (user_id, organization_id) do update set status = true
      where uo.status is distinct from true;
    end if;
    v_assign := admin.fn_assign_access(array[v_user], array[v_org.organization_id], v_org.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_actor, v_user, v_caller, p_auth_user_id, v_org.organization_id, v_org.role_id, '{}', array[v_org.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org.organization_id and ur.role_id = v_org.role_id and ur.status = true) then
      raise exception 'A requested role could not be granted.';
    end if;
    v_roles := v_roles + 1;
  end loop;

  -- 4: the requesting employee is LINKED, and a failure to link is a failure of the whole provisioning (the old
  --    code skipped silently when the employee was already linked or in another organization).
  if v_row.requesting_employee_id is not null then
    update wfo.wfo_employee
       set app_user_id = v_user, auth_user_id = p_auth_user_id
     where employee_id = v_row.requesting_employee_id
       and organization_id = v_row.requested_organization_id
       and app_user_id is null
       and auth_user_id is null;
    if not found then
      raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
    end if;
    v_linked := true;
  end if;

  -- 5: only now is the request Provisioned.
  update admin.user_creation_request
     set status = 'Provisioned', provisioned_by_user_id = v_actor, provisioned_by_auth_user_id = v_caller,
         provisioned_at = now(), created_app_user_id = v_user
   where user_creation_request_id = p_request_id;

  return jsonb_build_object(
    'app_user_id', v_user,
    'email', v_login,
    'organization_id', v_row.requested_organization_id,
    'roles_granted', v_roles,
    'employee_linked', v_linked
  );
end;
$function$;

-- wfo.fn_update_my_profile_photo
create or replace function wfo.fn_update_my_profile_photo(p_path text, p_updated_at timestamptz default now())
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_updated integer;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  update wfo.wfo_employee
  set profile_image_path = p_path,
      profile_image_updated_at = p_updated_at,
      updated_by = v_user_id,
      updated_at = now()
  where app_user_id = v_user_id;

  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'No employee record is linked to the current session.';
  end if;
end;
$function$;

-- wfo.fn_current_employee_id
create or replace function wfo.fn_current_employee_id()
returns uuid
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select e.employee_id
  from wfo.wfo_employee e
  where e.auth_user_id = auth.uid()
    and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated'
  order by e.created_at desc
  limit 1;
$function$;

-- wfo.fn_hire_employee
create or replace function wfo.fn_hire_employee(p_payload jsonb)
returns uuid
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_app_user_id bigint := nullif(p_payload ->> 'app_user_id', '')::bigint;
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

  -- "Convert App User to Employee": the App User must belong to THIS organization (never trust
  -- the browser beyond the id itself) and must not already be the current employment of someone
  -- else here -- the partial unique index (organization_id, app_user_id) where not terminated is
  -- the final backstop, this is the friendly pre-check.
  if v_app_user_id is not null then
    if not exists (select 1 from admin.user_organization uo where uo.user_id = v_app_user_id and uo.organization_id = v_org and uo.status) then
      raise exception 'That app user does not belong to this organization.' using errcode = '42501';
    end if;
    if exists (select 1 from wfo.wfo_employee e where e.app_user_id = v_app_user_id and e.organization_id = v_org and e.employment_status <> 'terminated') then
      raise exception 'That app user is already linked to a current employee in this organization.' using errcode = '23505';
    end if;
  end if;

  insert into wfo.wfo_employee (
    organization_id, app_user_id, auth_user_id, first_name, middle_name, last_name, preferred_name, work_email, work_phone,
    title, department_id, job_id, manager_employee_id, employment_type, employment_status,
    hire_date, last_working_date, work_location, previous_employee_id
  ) values (
    v_org, v_app_user_id,
    -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id written with app_user_id, from the same profile row.
    --    wfo.fn_current_employee_id now resolves the signed-in employee by auth_user_id, so an employee
    --    hired "as an existing app user" would otherwise be unresolvable until something else back-filled it.
    --    Null when no app user is linked (a legitimate no-login employee).
    (select au.auth_user_id from admin.app_user au where au.user_id = v_app_user_id),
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

-- wfo.fn_link_employee_login
create or replace function wfo.fn_link_employee_login(p_employee_id uuid, p_user_id bigint)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'Not authorized to link a login for this employee.' using errcode = '42501';
  end if;
  if not exists (select 1 from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org) then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if not exists (select 1 from admin.user_organization uo where uo.user_id = p_user_id and uo.organization_id = v_org and uo.status) then
    raise exception 'That login does not belong to this organization.' using errcode = '42501';
  end if;
  if exists (select 1 from wfo.wfo_employee where app_user_id = p_user_id and organization_id = v_org and employment_status <> 'terminated' and employee_id <> p_employee_id) then
    raise exception 'That login is already linked to another active employee.' using errcode = '23505';
  end if;

  update wfo.wfo_employee
  set app_user_id = p_user_id,
      auth_user_id = (select au.auth_user_id from admin.app_user au where au.user_id = p_user_id)
  where employee_id = p_employee_id and organization_id = v_org;
end;
$function$;

-- wfo.fn_eligible_app_users_for_employee
create or replace function wfo.fn_eligible_app_users_for_employee(p_search text default null)
returns table (user_id bigint, email text, display_name text)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org_id bigint;
begin
  if not admin.fn_has_interface_privilege_in_org(admin.fn_caller_organization_id(), array['WFO_RESOURCES']::text[], 'CREATE') then
    raise exception 'You are not authorized to create employees in this organization.';
  end if;

  v_org_id := admin.fn_caller_organization_id();
  if v_org_id is null then
    raise exception 'No active organization for the current session.';
  end if;

  return query
  select au.user_id, au.email::text, au.display_name::text
  from admin.app_user au
  where au.organization_id = v_org_id
    and au.status = true
    and (p_search is null or btrim(p_search) = '' or au.display_name ilike '%' || p_search || '%' or au.email ilike '%' || p_search || '%')
    and not exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = v_org_id
        and e.app_user_id = au.user_id
        and e.employment_status <> 'terminated'
    )
  order by au.display_name
  limit 25;
end;
$function$;

-- wfo.fn_request_employee_login
create or replace function wfo.fn_request_employee_login(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
returns bigint
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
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
  if v_employee.app_user_id is not null then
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

-- ---- the legacy policies, ALTERed back (20260930110000). Roles `public`, as they were.
do $$
begin
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee' and policyname = 'wfo_employee_profile_select') then
    alter policy wfo_employee_profile_select on wfo.wfo_employee to public
      using (app_user_id is not null and app_user_id = admin.fn_caller_user_id() and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_PROFILE']::text[], 'READ'));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_contact' and policyname = 'wfo_employee_contact_self_select') then
    alter policy wfo_employee_contact_self_select on wfo.wfo_employee_contact to public
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CONTACT']::text[], 'READ') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_contact.organization_id and e.employee_id = wfo_employee_contact.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_address' and policyname = 'wfo_employee_address_self_select') then
    alter policy wfo_employee_address_self_select on wfo.wfo_employee_address to public
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CONTACT']::text[], 'READ') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_address.organization_id and e.employee_id = wfo_employee_address.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_skill' and policyname = 'wfo_employee_skill_self_select') then
    alter policy wfo_employee_skill_self_select on wfo.wfo_employee_skill to public
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'READ') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_skill.organization_id and e.employee_id = wfo_employee_skill.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_skill' and policyname = 'wfo_employee_skill_self_insert') then
    alter policy wfo_employee_skill_self_insert on wfo.wfo_employee_skill to public
      with check (is_verified = false and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'CREATE') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_skill.organization_id and e.employee_id = wfo_employee_skill.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_skill' and policyname = 'wfo_employee_skill_self_update') then
    alter policy wfo_employee_skill_self_update on wfo.wfo_employee_skill to public
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'UPDATE') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_skill.organization_id and e.employee_id = wfo_employee_skill.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()))
      with check (is_verified = false and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'UPDATE'));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document' and policyname = 'wfo_employee_document_self_insert') then
    alter policy wfo_employee_document_self_insert on wfo.wfo_employee_document to public
      with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'CREATE') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_document.organization_id and e.employee_id = wfo_employee_document.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()));
  end if;
  if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_document' and policyname = 'wfo_employee_document_self_update') then
    alter policy wfo_employee_document_self_update on wfo.wfo_employee_document to public
      using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'UPDATE') and exists (select 1 from wfo.wfo_employee e where e.organization_id = wfo_employee_document.organization_id and e.employee_id = wfo_employee_document.employee_id and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()))
      with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'UPDATE'));
  end if;
end $$;

-- ---- the policies this migration ADDED (they did not exist before it)
do $$
declare r record;
begin
  for r in select * from (values
    ('wfo_employee_personal', 'wfo_employee_personal_self_select'), ('wfo_employee_certification', 'wfo_employee_certification_self_select'),
    ('wfo_employee_certification', 'wfo_employee_certification_self_insert'), ('wfo_employee_certification', 'wfo_employee_certification_self_update'),
    ('wfo_employee_document', 'wfo_employee_document_self_select')) v(t, p)
  loop
    if exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = r.t and policyname = r.p) then
      execute format('drop policy %I on wfo.%I', r.p, r.t);
    end if;
  end loop;
end $$;

-- ---- storage policies, back to the legacy numeric-id rule (ALTER, never DROP)
do $$
begin
  execute $p$alter policy "employee manages own profile photo" on storage.objects to public
    using (bucket_id = 'employee-profile-images' and (storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1))
    with check (bucket_id = 'employee-profile-images' and (storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1))$p$;
  execute $p$alter policy "employee manages own documents" on storage.objects to public
    using (bucket_id = 'employee-documents' and (storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1))
    with check (bucket_id = 'employee-documents' and (storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1))$p$;
exception when insufficient_privilege then
  raise exception 'Rollback 20260930305000: this session may not alter policies on storage.objects; run this part from an account that owns it. Nothing was changed.';
end $$;

-- ---- the guard, the helper and the backfill function (created by that migration)
drop trigger if exists trg_wfo_employee_app_user_id_readonly on wfo.wfo_employee;
drop function if exists wfo.fn_wfo_employee_app_user_id_readonly();
drop function if exists wfo.fn_is_own_employee_record(bigint, uuid);
drop function if exists wfo.fn_backfill_employee_auth_user_id(boolean);

-- ---- ACL: the legacy functions are NOT reopened to PUBLIC / anon (L2); the request role keeps what it had
revoke all on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) from public, anon, authenticated, service_role;
grant execute on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) to postgres;

do $$
declare v_bad text;
begin
  if to_regprocedure('wfo.fn_wfo_employee_app_user_id_readonly()') is not null
     or to_regprocedure('wfo.fn_backfill_employee_auth_user_id(boolean)') is not null then
    raise exception 'Post-condition failed: a 305000 function survived the rollback.';
  end if;
  select string_agg(policyname, ', ') into v_bad from pg_policies where schemaname = 'wfo' and policyname in
    ('wfo_employee_personal_self_select', 'wfo_employee_certification_self_select', 'wfo_employee_certification_self_insert', 'wfo_employee_certification_self_update', 'wfo_employee_document_self_select');
  if v_bad is not null then
    raise exception 'Post-condition failed: an added policy survived the rollback: %', v_bad;
  end if;
  if exists (select 1 from pg_trigger where tgrelid = 'wfo.wfo_employee'::regclass and tgname = 'trg_wfo_employee_app_user_id_readonly') then
    raise exception 'Post-condition failed: the read-only trigger survived the rollback.';
  end if;
end $$;

commit;

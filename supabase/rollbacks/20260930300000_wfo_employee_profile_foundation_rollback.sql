-- Rollback for 20260930300000_wfo_employee_profile_foundation.sql.
--
-- WHAT THIS REVERSES: everything that migration introduces or replaces --
--   * restores wfo.fn_provision_employee(jsonb) to its 20260930270000 body and wfo.fn_my_profile_summary() to its 20260930110100 body (both md5-guarded);
--   * drops the thirteen functions the migration introduces;
--   * drops the unique index and the columns wfo.wfo_employee.creation_request_id and admin.role.org_assignable.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. NO EMPLOYEE, PROFILE, CONTACT, ADDRESS, SKILL, CERTIFICATION OR GRANT DATA IS REMOVED. Rows written while the migration was applied stay.
--   L2. DROPPING admin.role.org_assignable DISCARDS every marker a platform administrator set. Record which roles were marked first:
--         select role_id, role_code from admin.role where org_assignable;
--       After the rollback the restored 270000 body again offers every organization-enabled global role except ADMIN (finding F1).
--   L3. DROPPING creation_request_id DISCARDS the replay keys of employees created meanwhile; a replay of an old request would then create a duplicate.
--   L4. ORDER WITH THE FRONTEND AND THE EDGE FUNCTION. The 300000-era screens call wfo.fn_my_profile, wfo.fn_assignable_roles and the access functions;
--       the 300000-era provision-employee calls wfo.fn_employee_by_request. Ship the previous frontend and Edge Function FIRST, or those calls fail.
--       (provision-employee fails CLOSED: a missing replay lookup refuses to mint.)
--   L5. THE RESTORED My Profile SUMMARY AGAIN KEYS ON THE NUMERIC PROFILE ID and returns a row per organization (finding F5).
--
-- Safe to run when the migration was never applied: the guards accept either body, every DROP is IF EXISTS.

begin;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 is null then raise exception 'Rollback guard: wfo.fn_provision_employee(jsonb) does not exist.'; end if;
  if v_md5 <> '8be18e976f3e469c5beb8dd55a5626f3' and v_md5 <> 'a27458e4708b0ac19ddc54a6175ae219' then
    raise exception 'Rollback guard: wfo.fn_provision_employee has been changed since 20260930300000 (current md5 %). Restoring the 20260930270000 body would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_my_profile_summary()');
  if v_md5 is null then raise exception 'Rollback guard: wfo.fn_my_profile_summary() does not exist.'; end if;
  if v_md5 <> '126e37d7c3f5fa49a3f02bea36b4f4b6' and v_md5 <> '65daa1661859ae9e8bfcfe2c91c36452' then
    raise exception 'Rollback guard: wfo.fn_my_profile_summary has been changed since 20260930300000 (current md5 %). Restoring the 20260930110100 body would overwrite that change.', v_md5;
  end if;
end $$;

-- The 20260930270000 body, verbatim.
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
        and (r.organization_id is null or r.organization_id = v_org)
    ) then
      raise exception 'Role % cannot be assigned for application % in this organization.', v_entry.role_id, v_entry.application_id using errcode = '42501';
    end if;
    if not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_entry.role_id and oro.status = true) then
      raise exception 'Role % is not enabled for this organization.', v_entry.role_id using errcode = '42501';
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
  end if;
  select e.employee_number into v_emp_no from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── ROLES, through the one materialization routine; every requested role must actually exist afterwards ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e order by 1, 2
  loop
    v_assign := admin.fn_assign_access(array[v_profile], array[v_org], v_entry.role_id);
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
    if not admin.fn_can_reset_user_credentials(v_profile) then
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

-- The 20260930110100 body, verbatim.
create or replace function wfo.fn_my_profile_summary()
returns table (
  employee_id uuid,
  first_name text,
  last_name text,
  employee_number text,
  work_email text,
  title text,
  employment_status text,
  department_name text,
  job_title text,
  manager_name text,
  profile_image_path text,
  profile_image_updated_at timestamptz
)
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select
    e.employee_id, e.first_name, e.last_name, e.employee_number, e.work_email, e.title, e.employment_status,
    d.department_name, j.job_title,
    case when m.employee_id is not null then m.first_name || ' ' || m.last_name else null end,
    e.profile_image_path, e.profile_image_updated_at
  from wfo.wfo_employee e
  left join wfo.wfo_department d on d.department_id = e.department_id
  left join wfo.wfo_job j on j.job_id = e.job_id
  left join wfo.wfo_employee m on m.employee_id = e.manager_employee_id
  where e.app_user_id = admin.fn_caller_user_id();
$function$;

drop function if exists wfo.fn_save_my_certification(uuid, jsonb);
drop function if exists wfo.fn_save_my_skill(uuid, integer);
drop function if exists wfo.fn_update_my_profile(jsonb);
drop function if exists wfo.fn_my_profile();
drop function if exists wfo.fn_revoke_employee_role(uuid, bigint);
drop function if exists wfo.fn_grant_employee_role(uuid, bigint, bigint);
drop function if exists wfo.fn_employee_access(uuid);
drop function if exists wfo.fn_write_employee_profile(bigint, uuid, jsonb);
drop function if exists wfo.fn_employee_foundation_ready();
drop function if exists wfo.fn_employee_by_request(uuid);
drop function if exists wfo.fn_assignable_roles();
drop function if exists admin.fn_role_within_caller_authority(bigint, bigint);
drop function if exists admin.fn_set_role_org_assignable(bigint, boolean);

drop index if exists wfo.wfo_employee_creation_request_key;
alter table wfo.wfo_employee drop column if exists creation_request_id;
alter table admin.role drop column if exists org_assignable;

-- The restored functions keep the ACLs the earlier migrations gave them (CREATE OR REPLACE never changes privileges); restated so this file does not depend on that.
revoke all on function wfo.fn_provision_employee(jsonb) from public, anon, authenticated, service_role;
grant  execute on function wfo.fn_provision_employee(jsonb) to authenticated, postgres;
revoke all on function wfo.fn_my_profile_summary() from public;
grant  execute on function wfo.fn_my_profile_summary() to authenticated;

do $$
begin
  if to_regprocedure('wfo.fn_my_profile()') is not null or to_regprocedure('wfo.fn_assignable_roles()') is not null or to_regprocedure('wfo.fn_employee_access(uuid)') is not null then
    raise exception 'Post-condition failed: a 300000 function survived the rollback.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = 'a27458e4708b0ac19ddc54a6175ae219') then
    raise exception 'Post-condition failed: wfo.fn_provision_employee is not the 20260930270000 body.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'wfo.fn_my_profile_summary()'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '65daa1661859ae9e8bfcfe2c91c36452') then
    raise exception 'Post-condition failed: wfo.fn_my_profile_summary is not the 20260930110100 body.';
  end if;
  if exists (select 1 from information_schema.columns where (table_schema = 'admin' and table_name = 'role' and column_name = 'org_assignable')
                                                       or (table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'creation_request_id')) then
    raise exception 'Post-condition failed: a 300000 column survived the rollback.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

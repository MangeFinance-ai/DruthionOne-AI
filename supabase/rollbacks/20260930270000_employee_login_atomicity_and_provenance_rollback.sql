-- Rollback for 20260930270000_employee_login_atomicity_and_provenance.sql.
--
-- WHAT THIS REVERSES: everything that migration introduces or replaces --
--   * restores wfo.fn_provision_employee(jsonb) to its 20260930250000 body (md5-guarded; the body below is that migration's,
--     verbatim);
--   * drops wfo.fn_assert_login_provenance(uuid, text) and wfo.fn_can_provision_employee_login().
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. NO DATA IS REMOVED. Employees, login profiles, memberships, role grants and PASSWORD_SET_BY_ADMIN audit rows written
--       while the migration was applied stay, as does the app_metadata.provisioning stamp on the Auth users the Edge Function
--       created (it is inert: the restored function never reads it).
--   L2. ORDER WITH THE EDGE FUNCTION. The 270000-era provision-employee calls wfo.fn_can_provision_employee_login() as its
--       pre-flight; once this file drops it, that function FAILS CLOSED (503) -- it cannot mint against the restored RPC, which
--       has neither the provenance check nor the in-transaction credential gate. Undeploy provision-employee (or redeploy its
--       250000-era revision) as part of the same change; do not leave the 270000-era one running.
--   L3. THE RESTORED 250000 RPC APPLIES NO PASSWORD AT ALL and trusts a caller-supplied auth_user_id in mode 'new' (finding G2 in
--       the migration header). Rolling back deliberately reopens that.
--   L4. 'Add Login' (mode 'add') stops working: the screen shows an error, not a legacy fallback.
--
-- Safe to run when the migration was never applied: the guard accepts either body, every DROP is IF EXISTS.

begin;

do $$
declare
  v_cur text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_cur is null then
    raise exception 'Rollback guard: wfo.fn_provision_employee(jsonb) does not exist.';
  end if;
  if v_cur <> 'a27458e4708b0ac19ddc54a6175ae219' and v_cur <> 'ae89b5f8ce5fe485dab6ab966f75a934' then
    raise exception 'Rollback guard: wfo.fn_provision_employee has been changed since 20260930270000 (current md5 %). Restoring the 20260930250000 body would overwrite that change.', v_cur;
  end if;
end $$;

-- The 20260930250000 body, verbatim.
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
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if v_mode not in ('none', 'new', 'existing') then
    raise exception 'Unsupported login mode.' using errcode = '23514';
  end if;
  if not wfo.fn_can_provision_employee(v_mode <> 'none') then
    raise exception 'Not authorized to create an employee%.', case when v_mode <> 'none' then ' with an application login' else '' end
      using errcode = '42501';
  end if;
  if v_emp_json is null then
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
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_emp_json ->> 'preferred_name', '')), ''), btrim(coalesce(v_emp_json ->> 'first_name', '') || ' ' || coalesce(v_emp_json ->> 'last_name', '')));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_emp_json ->> 'work_email', v_emp_json ->> 'work_email',
      v_display, v_emp_json ->> 'first_name', v_emp_json ->> 'last_name', v_emp_json ->> 'work_phone', 'ACTIVE'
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
  v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end,
                                          case when v_mode = 'none' then null else v_profile end, v_emp_json);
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

  return jsonb_build_object(
    'employee_id', v_emp,
    'employee_number', v_emp_no,
    'login_mode', v_mode,
    'auth_user_id', case when v_mode = 'none' then null else v_auth end,
    'roles_granted', v_granted
  );
end;
$function$;

drop function if exists wfo.fn_can_provision_employee_login();
drop function if exists wfo.fn_assert_login_provenance(uuid, text);

-- The restored function keeps the ACL 250000 gave it (CREATE OR REPLACE never changes privileges); restated so this file does not depend on that.
revoke all on function wfo.fn_provision_employee(jsonb) from public, anon, authenticated, service_role;
grant  execute on function wfo.fn_provision_employee(jsonb) to authenticated, postgres;

do $$
begin
  if to_regprocedure('wfo.fn_can_provision_employee_login()') is not null or to_regprocedure('wfo.fn_assert_login_provenance(uuid,text)') is not null then
    raise exception 'Post-condition failed: a 270000 function survived the rollback.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = 'ae89b5f8ce5fe485dab6ab966f75a934') then
    raise exception 'Post-condition failed: wfo.fn_provision_employee is not the 20260930250000 body.';
  end if;
end $$;

commit;

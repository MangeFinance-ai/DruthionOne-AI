-- Adds a narrowly scoped WFO authorization helper for employee login provisioning, and switches wfo.fn_provision_employee to use it
-- instead of admin.fn_can_reset_user_credentials() -- which is preserved completely unchanged for every Administration Hub credential-reset
-- flow that already, correctly, relies on it.
--
-- NOT APPLIED to any database except the rehearsed, explicitly-approved run against DruthionOne on 2026-09-27.
-- ROLLBACK: supabase/rollbacks/20260930303000_wfo_employee_login_authorization_helper_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   wfo.fn_provision_employee's login branch called admin.fn_can_reset_user_credentials(v_profile) to enforce strict credential dominance
--   (240000: a creator may not set a password for someone whose effective access would equal or exceed their own). That function ALSO
--   requires admin.fn_can_manage_user_organization(v_home, 'UPDATE') -- gated on the Administration Hub's own APP_USERS / ACCESS_CONTROL
--   interfaces (confirmed live). A WFO-only caller, correctly scoped to WFO interfaces only (20260930302000 fixed the same defect in
--   wfo.fn_can_provision_employee itself), can never hold either Hub interface, so login creation still failed one call deeper even after
--   that fix, with "You cannot create this login: its access would equal or exceed your own, or you may not manage users in this
--   organization."
--
--   admin.fn_can_reset_user_credentials is deliberately NOT changed here: it is shared by every Administration Hub credential-reset screen,
--   its blast radius is platform-wide, and it is doing exactly what it was built for there. This migration adds a SEPARATE, narrow
--   authorization path for the one call site that needed a different, WFO-scoped answer.
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   PART A: wfo.fn_can_provision_employee_login(p_target_auth_user_id uuid, p_organization_id bigint) -- internal only (no role holds direct
--     EXECUTE; called from inside wfo.fn_provision_employee's own SECURITY DEFINER body, exactly like fn_effective_interface_privileges and
--     fn_role_within_caller_authority). It verifies, and only, the five things this fix requires:
--       1. the caller holds WFO employee-provisioning-with-login authority (wfo.fn_can_provision_employee(true), unchanged, 20260930302000);
--       2. the caller's OWN active organization is the target organization -- no cross-organization provisioning;
--       3. the target Auth identity is an ACTIVE member of that same organization;
--       4. the target's effective access in that organization (once granted) is a subset of the caller's own -- strict dominance, scoped to
--          this one organization only (not a cross-organization sweep the way admin.fn_can_reset_user_credentials performs, because a
--          brand-new employee-with-login has exactly one organization at the point this runs);
--       5. it grants NOTHING beyond a true/false answer to THIS ONE CALL SITE -- it is not a general credential-reset gate, is never
--          referenced by any Administration Hub screen, and holding WFO employee-provisioning authority never implies platform or
--          Administration Hub credential-reset authority under this function or any other.
--   PART B: wfo.fn_provision_employee -- one line changed (the call site), everything else byte-identical to the live predecessor body.
--
-- ============================================================================================

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare v_md5 text;
begin
  if to_regprocedure('wfo.fn_provision_employee(jsonb)') is null then
    raise exception '20260930303000: wfo.fn_provision_employee(jsonb) does not exist.';
  end if;
  if to_regprocedure('wfo.fn_can_provision_employee(boolean)') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null then
    raise exception '20260930303000 requires wfo.fn_can_provision_employee(boolean), admin.fn_caller_organization_id() and admin.fn_effective_interface_privileges(uuid,bigint).';
  end if;
  if to_regprocedure('wfo.fn_can_provision_employee_login(uuid,bigint)') is not null then
    raise exception '20260930303000: wfo.fn_can_provision_employee_login(uuid,bigint) already exists -- this migration only ever creates it.';
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 <> '8be18e976f3e469c5beb8dd55a5626f3' and v_md5 <> '5b0cf9b5354831b5970c8c14aaf5b493' then
    raise exception '20260930303000: wfo.fn_provision_employee has changed since the captured predecessor body (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: THE NEW WFO-SCOPED AUTHORIZATION HELPER
-- ============================================================================================
create or replace function wfo.fn_can_provision_employee_login(p_target_auth_user_id uuid, p_organization_id bigint)
returns boolean
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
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
  ) then
    return false;
  end if;

  return true;
end;
$function$;

-- Internal only: no role holds direct EXECUTE. Called from inside wfo.fn_provision_employee's own SECURITY DEFINER body -- the definer
-- (postgres) always has implicit rights to its own function, regardless of this revoke. This is what "grants nothing beyond a true/false
-- answer to this one call site" (requirement 5) means in SQL: no client-facing role, no Edge Function, no other RPC can call this directly.
revoke all on function wfo.fn_can_provision_employee_login(uuid, bigint) from public, anon, authenticated, service_role;

-- ============================================================================================
-- PART B: wfo.fn_provision_employee -- one line changed, everything else byte-identical to the captured predecessor body
-- ============================================================================================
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
  if v_mode not in ('none', 'new', 'add') then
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
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_found.preferred_name, '')), ''), btrim(v_found.first_name || ' ' || v_found.last_name));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_found.work_email, v_found.work_email,
      v_display, v_found.first_name, v_found.last_name, v_found.work_phone, 'ACTIVE'
    );
  end if;

  -- ── EMPLOYEE ──
  if v_mode = 'add' then
    -- Auth UUID is the login link. app_user_id is transitional legacy compatibility and this path never writes it.
    update wfo.wfo_employee set auth_user_id = v_auth where employee_id = v_emp_id and organization_id = v_org;
    v_emp := v_emp_id;
  else
    v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end,
                                            null, v_emp_json);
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

-- ============================================================================================
-- PART C: POST-CONDITIONS
-- ============================================================================================
do $$
declare v_md5 text;
begin
  if to_regprocedure('wfo.fn_can_provision_employee_login(uuid,bigint)') is null then
    raise exception '20260930303000 postcondition failed: wfo.fn_can_provision_employee_login(uuid,bigint) does not exist.';
  end if;
  if has_function_privilege('public', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('authenticated', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_can_provision_employee_login(uuid,bigint)', 'EXECUTE') then
    raise exception '20260930303000 postcondition failed: wfo.fn_can_provision_employee_login must not be directly executable by any client-facing role.';
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 <> '5b0cf9b5354831b5970c8c14aaf5b493' then
    raise exception '20260930303000 postcondition failed: wfo.fn_provision_employee body does not match the expected fixed body (md5 %).', v_md5;
  end if;
  if exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)') and p.prosrc like '%fn_can_reset_user_credentials%') then
    raise exception '20260930303000 postcondition failed: wfo.fn_provision_employee still references admin.fn_can_reset_user_credentials.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)') and p.prosrc like '%fn_can_provision_employee_login%') then
    raise exception '20260930303000 postcondition failed: wfo.fn_provision_employee does not call the new helper.';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_provision_employee(jsonb)', 'EXECUTE') then
    raise exception '20260930303000 postcondition failed: authenticated lost EXECUTE on wfo.fn_provision_employee.';
  end if;

  -- admin.fn_can_reset_user_credentials itself is untouched: still there, still callable by whatever already could.
  if to_regprocedure('admin.fn_can_reset_user_credentials(bigint)') is null then
    raise exception '20260930303000 postcondition failed: admin.fn_can_reset_user_credentials(bigint) must still exist, unmodified.';
  end if;
end $$;

commit;

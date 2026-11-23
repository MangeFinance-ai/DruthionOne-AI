-- Employee login provisioning becomes ATOMIC and PROVENANCE-CHECKED, and an existing employee can be given a login.
--
-- DEPENDS ON 20260930230000, 240000, 250000 and 260000. NOT APPLIED to any database. Do not apply until Backend Phase 1 has
-- been rehearsed on a scratch copy; this file is part of that rehearsal, after 260000.
-- ROLLBACK: supabase/rollbacks/20260930270000_employee_login_atomicity_and_provenance_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS (three findings about 250000, all verified in its source)
-- ============================================================================================
--   G1. The creator's password was NOT part of the all-or-nothing transaction. The Edge Function created the account with a
--       random secret, committed, and only then tried to set the typed password -- behind the credential-reset gate. A creator
--       who failed the gate got an employee and a login with NO usable password and a recovery email instead: a partial success.
--   G2. wfo.fn_provision_employee is executable by `authenticated` and, in mode 'new', accepted ANY caller-supplied
--       auth_user_id. It checked that the identity matched the login email and was unlinked to an app user -- not that the
--       account was created for this request. An unlinked Auth user (a crashed run's orphan, a dashboard-created user) could
--       be adopted by anyone who knew its UUID.
--   G3. An employee created WITHOUT a login could only be given one through the request/approval path or by linking a legacy
--       numeric app_user. There was no organization-administrator "Add Login".
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   1. wfo.fn_assert_login_provenance(uuid, text) -- postgres-only. The Auth user must carry
--      raw_app_meta_data.provisioning = {purpose: 'employee-login', caller: <auth.uid()>, request_id: <this call's>, created_at}
--      (app_metadata is writable ONLY with the service-role key, so a browser cannot forge it), must have been created within
--      the last 5 minutes (auth.users.created_at is the authority, not the stamp), and must not already be an employee.
--   2. wfo.fn_provision_employee is replaced (CREATE OR REPLACE; ACLs unchanged). Everything not listed here is byte-identical
--      to 250000:
--        * mode 'new' calls the provenance check before it writes anything;
--        * NEW mode 'add' -- Add Login: payload {"employee_id": uuid, "login": {"mode": "add", "auth_user_id", "login_email",
--          "request_id"}, "access": [...]}. The employee row is locked and PRESERVED (never a second one), must belong to the
--          caller's ACTIVE organization, have no login and not be terminated; the identity is then linked and the roles granted;
--        * for 'new' and 'add', admin.fn_can_reset_user_credentials(<new profile>) is evaluated AFTER the roles exist, INSIDE the
--          transaction. The Edge Function now creates the account WITH the typed password and must_change_password in ONE Auth
--          call, so this is the moment the strict-dominance rule (240000) is enforced: a refusal raises, the transaction rolls
--          back, and the Edge Function deletes the account it created. It also writes the PASSWORD_SET_BY_ADMIN audit row here,
--          atomically, instead of the Edge Function doing it after the commit;
--        * mode 'existing' (conversion of an existing member) is UNCHANGED and is no longer reachable from any screen. It stays
--          only for records that predate the model; see docs/WFO-PERSON-CREATION-PATHS.md.
--   3. wfo.fn_can_provision_employee_login() -- the pre-flight for the two login-minting workflows. It is a thin alias of
--      fn_can_provision_employee(true), and it exists so a database that predates THIS file answers "function not found" -- a
--      specific, checkable state. The Edge Function refuses to mint, and the screens show "upgrade pending", against a database
--      whose RPC would neither check provenance nor the credential gate.
--
-- ⚠️ NOTHING HERE READS OR WRITES admin.app_user.user_id AS IDENTITY. The compatibility profile is still created and linked
--    (admin.fn_create_login_profile, exactly as 250000 does); fn_can_reset_user_credentials(bigint) and user_activation_event
--    still key on its numeric id, INSIDE the database only. The employee is keyed by the Auth UUID.
-- ⚠️ ORDER WITH THE EDGE FUNCTION: apply this BEFORE deploying the 270000-era provision-employee. That function fails closed
--    (503) while wfo.fn_can_provision_employee_login() does not exist, so it can never mint against the 250000 RPC.
-- ⚠️ NOT COVERED: an Auth user minted and then abandoned by a crash between the two steps is not swept (see the runbook note in
--    docs/WFO-PERSON-CREATION-PATHS.md). Its provenance expires after 5 minutes, so it cannot be adopted afterwards.

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare
  v_md5 text;
begin
  if to_regprocedure('wfo.fn_provision_employee(jsonb)') is null
     or to_regprocedure('wfo.fn_can_provision_employee(boolean)') is null
     or to_regprocedure('admin.fn_create_login_profile(uuid,bigint,text,text,text,text,text,text,text,text)') is null
     or to_regprocedure('admin.fn_can_reset_user_credentials(bigint)') is null
     or to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)') is null then
    raise exception '20260930270000 requires 20260930230000, 240000 and 250000 to be applied first.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'work_location_id') then
    raise exception '20260930270000 requires 20260930260000 to be applied first (it builds on the structured-location employee record).';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 <> 'ae89b5f8ce5fe485dab6ab966f75a934' and v_md5 <> 'a27458e4708b0ac19ddc54a6175ae219' then
    raise exception 'wfo.fn_provision_employee has changed since 20260930250000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: PROVENANCE GUARD (postgres-only)
-- ============================================================================================
-- The Auth user is created by the provision-employee Edge Function with the service-role key, in ONE Auth Admin call that also
-- sets the creator-typed password and must_change_password, and stamps app_metadata.provisioning. This function is what makes
-- that stamp mean something: it is checked by the RPC, in the same transaction that links the identity.
create or replace function wfo.fn_assert_login_provenance(p_auth_user_id uuid, p_request_id text)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'auth', 'pg_temp'
as $function$
declare
  v_prov    jsonb;
  v_created timestamptz;
begin
  select u.raw_app_meta_data -> 'provisioning', u.created_at into v_prov, v_created
  from auth.users u
  where u.id = p_auth_user_id;

  -- One message for every mismatch: the caller learns only that this identity was not created for this request.
  if not found
     or v_prov is null or jsonb_typeof(v_prov) <> 'object'
     or v_prov ->> 'purpose' is distinct from 'employee-login'
     or v_prov ->> 'caller' is distinct from auth.uid()::text
     or coalesce(p_request_id, '') = '' or v_prov ->> 'request_id' is distinct from p_request_id
     or v_created < now() - interval '5 minutes'
     or v_created > now() + interval '1 minute' then
    raise exception 'That login identity was not created for this request.' using errcode = '42501';
  end if;

  if exists (select 1 from wfo.wfo_employee e where e.auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an employee.' using errcode = '23505';
  end if;
end;
$function$;

-- ============================================================================================
-- PART B: THE PRE-FLIGHT (a version marker as much as an authorization check; see WHAT THIS FILE DOES, item 3)
-- ============================================================================================
create or replace function wfo.fn_can_provision_employee_login()
returns boolean
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select wfo.fn_can_provision_employee(true)
$function$;

-- ============================================================================================
-- PART C: wfo.fn_provision_employee -- Employee + (optionally) Login + Access, ONE transaction
-- ============================================================================================
-- payload = {
--   "employee":    {first_name, middle_name, last_name, preferred_name, work_email, work_phone, title, department_id, job_id,
--                   manager_employee_id, employment_type, employment_status, hire_date, work_location_id},   -- not for 'add'
--   "employee_id": uuid,                                                                                    -- only for 'add'
--   "login":  {"mode": "none" | "new" | "add" | "existing", "auth_user_id": uuid, "login_email": text, "request_id": text},
--   "access": [ {"application_id": n, "role_id": n}, ... ]
-- }
--
-- ⚠️ THE ORGANIZATION IS NEVER IN THE PAYLOAD. It is the caller's ACTIVE organization, derived server-side, so a crafted request
--    cannot provision into another one -- or attach a login to another organization's employee ('add' finds the employee only
--    inside the caller's organization). Every application must be effectively provisioned to it, and every role must be a global
--    template or owned by it, active for the application and enabled for it.
-- ⚠️ "new" and "add" NEVER trust the identity they are handed: see fn_assert_login_provenance. "none" creates the employee
--    ONLY. "existing" is the retired conversion path (UNCHANGED from 250000, not reachable from any screen).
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

-- ============================================================================================
-- PART D: EXPLICIT REVOKE / GRANT and post-conditions
-- ============================================================================================
revoke all on function wfo.fn_assert_login_provenance(uuid, text)  from public, anon, authenticated, service_role;
revoke all on function wfo.fn_can_provision_employee_login()       from public, anon, authenticated, service_role;
revoke all on function wfo.fn_provision_employee(jsonb)            from public, anon, authenticated, service_role;
grant  execute on function wfo.fn_assert_login_provenance(uuid, text) to postgres;
grant  execute on function wfo.fn_can_provision_employee_login()      to authenticated, postgres;
grant  execute on function wfo.fn_provision_employee(jsonb)           to authenticated, postgres;

do $$
declare
  v_fn text;
  v_role text;
begin
  foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
    if has_function_privilege(v_role, 'wfo.fn_assert_login_provenance(uuid,text)'::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: role % can EXECUTE the internal helper wfo.fn_assert_login_provenance.', v_role;
    end if;
  end loop;

  foreach v_fn in array array['wfo.fn_can_provision_employee_login()', 'wfo.fn_provision_employee(jsonb)'] loop
    if has_function_privilege('anon', v_fn::regprocedure, 'EXECUTE') or has_function_privilege('service_role', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: anon or service_role can EXECUTE %.', v_fn;
    end if;
    if not has_function_privilege('authenticated', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: authenticated cannot EXECUTE %.', v_fn;
    end if;
  end loop;

  if not exists (select 1 from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure and position('fn_assert_login_provenance' in p.prosrc) > 0) then
    raise exception 'Post-condition failed: wfo.fn_provision_employee does not call the provenance check.';
  end if;
end $$;

commit;

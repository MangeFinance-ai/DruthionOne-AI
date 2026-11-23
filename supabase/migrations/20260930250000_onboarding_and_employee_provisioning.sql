-- Organization onboarding, Workforce employee provisioning, and request provisioning -- one identity
-- contract, three transactional workflows.
--
-- DEPENDS ON 20260930230000_auth_uuid_identity_core.sql. NOT APPLIED to any database (verified read-only
-- against live DruthionOne on 2026-09-25). Do not apply to production or deploy the Edge Functions that
-- call these RPCs until the Backend Phase 1 migrations have been rehearsed and approved.
--
-- ============================================================================================
-- THE IDENTITY CONTRACT (approved)
-- ============================================================================================
--   auth.users.id  ->  wfo.wfo_employee.auth_user_id
--   employee_id (uuid)   = the internal Workforce key
--   employee_number      = the readable HR identifier (system-generated 'EMP-######', immutable)
-- Nothing in this file's SIGNATURES, PAYLOADS or RETURN VALUES carries admin.app_user.user_id. The legacy
-- admin.app_user row still has to exist for one reason only: admin.user_organization.user_id and
-- admin.user_role.user_id are NOT NULL foreign keys to it (a decision confirmed 2026-09-24: legacy columns
-- stay required and dual-written until a zero-dependency audit). It is created here as a COMPATIBILITY
-- PROFILE by one internal helper (admin.fn_create_login_profile), from the Auth identity, and is never read
-- to make an authorization decision. That is not a new runtime dependency; it is the existing one, kept in
-- exactly one place.
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   1. DATA: wires the Administration Hub (application_code 'ROOT') to its administrator template
--      DTS_CORE_ADMIN via admin.application.default_admin_role_code, so every application -- the hub included --
--      resolves its administrator role from configuration the same way. See PART A for what that grants.
--   2. admin.fn_complete_organization_setup(jsonb): ONE transaction -- organization, its applications
--      (Administration Hub is mandatory and always included), the first administrator's login profile and
--      primary membership, ORG_ADMIN, every selected application's configured administrator role with its full
--      interface set, the administrator's Workforce employee record. Idempotent: a repeat converges to the same
--      state, creates nothing twice, and audits nothing twice.
--   3. wfo.fn_provision_employee(jsonb): ONE transaction -- employee with a NEW login, with an EXISTING login
--      (conversion; never a second Auth user), or without a login; membership and role grants in the same call.
--   4. admin.fn_provision_app_user_from_request(bigint, uuid): the request -> Auth user -> membership ->
--      employee -> roles -> Provisioned order. The old one-argument form created an app_user with an
--      organization_id BEFORE any Auth user or primary membership existed; it is retired to a refusing stub.
--   5. Supporting: a one-per-call pre-flight (wfo.fn_can_provision_employee), the conversion list
--      (wfo.fn_eligible_logins_for_employee), and three postgres-only internal helpers.
--   No new tables. No destructive change. Every new function has explicit REVOKE/GRANT (PART G).
--
-- ============================================================================================
-- SCHEMA GAPS FOUND (reported, deliberately NOT closed with new tables or policies)
-- ============================================================================================
--   G1. The generic audit table app_audit.event requires a LEGACY actor_user_id (bigint NOT NULL) and
--       admin.access_change_audit only allows action ASSIGN/REMOVE. Audit here is therefore the existing
--       ASSIGN rows (now carrying actor/target Auth UUIDs) written ONLY when a grant actually created rows, so
--       a retry never audits twice. An "organization onboarded" / "employee provisioned" event has no
--       Auth-keyed home; adding one is a schema decision for you, not a side effect of this migration.
--   G2. Employee Number is system-generated and immutable (trigger wfo.fn_wfo_employee_assign_number refuses a
--       supplied value). It is READ BACK after creation; it can never be a form input.
--   G3. Profile Image: storage bucket employee-profile-images has ONE policy, "employee manages own profile
--       photo" (self only). An administrator cannot upload a photo for a new employee. Closing that needs a new
--       storage policy (a security decision); the create flows omit the field and the employee adds their own.
--   G4. Department / Job / Manager for a brand-new organization: there are none to choose from (they are
--       organization-scoped rows). The organization wizard therefore captures the administrator's job as the
--       free-text wfo_employee.title and leaves department/job/manager null. The employee flow validates all
--       three against the ACTIVE organization (trigger wfo.fn_wfo_employee_validate_linkage already refuses
--       cross-organization values).
--   G5. A non-root Organization Admin creating a child organization cannot complete onboarding:
--       admin.fn_assign_access requires privileges IN the new organization, which no one holds before its first
--       grant. That is the existing behaviour of fn_onboard_organization too. Closing it means a new internal
--       materialization primitive or ancestor-scoped authority -- an access-control semantics change, not
--       done here. The platform-administrator path (the wizard's home, "Platform administration") works.
--   G6. app_user.account_state 'ACTIVE_PENDING_ACCESS' (set by set-temporary-password at activation) says
--       "pending access" although request provisioning now assigns roles before activation. Cosmetic label; not
--       changed here.
--   G7. "DTS Core -> DTS_CORE_ADMIN": the role EXISTS (role 38, 24 FULL_ACCESS interfaces) but was deliberately
--       left unwired (default_admin_role_code NULL for ROOT) by 20260930220000. PART A wires it on the user's
--       explicit instruction.
--
-- ROLLBACK: supabase/rollbacks/20260930250000_onboarding_and_employee_provisioning_rollback.sql

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
begin
  if to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null
     or to_regprocedure('admin.fn_legacy_user_id_for(uuid)') is null
     or to_regprocedure('admin.fn_assert_identity_pair()') is null then
    raise exception '20260930250000 requires 20260930230000_auth_uuid_identity_core.sql to be applied first.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'auth_user_id') then
    raise exception 'wfo.wfo_employee.auth_user_id is required (added by 20260930230000).';
  end if;
  if to_regprocedure('admin.fn_assign_access(bigint[],bigint[],bigint)') is null
     or to_regprocedure('admin.fn_provision_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[])') is null
     or to_regprocedure('admin.fn_can_create_organization(bigint)') is null
     or to_regprocedure('admin.fn_grant_application_admin_access_core(bigint,bigint)') is null
     or to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null
     or to_regprocedure('admin.fn_can_manage_user_organization(bigint,text)') is null then
    raise exception 'A function this migration builds on is missing.';
  end if;
  if not exists (select 1 from admin.role r
                  where r.role_code = 'DTS_CORE_ADMIN' and r.organization_id is null and r.status = true)
     or not exists (select 1 from admin.role_application ra join admin.role r on r.role_id = ra.role_id
                     where r.role_code = 'DTS_CORE_ADMIN' and r.organization_id is null and ra.status = true) then
    raise exception 'The DTS_CORE_ADMIN administrator template (with its role_application row) must exist before it is wired to the Administration Hub.';
  end if;
end $$;

-- ============================================================================================
-- PART A: DATA -- the Administration Hub's administrator role comes from configuration
-- ============================================================================================
-- 20260930220000 seeded DTS_CORE_ADMIN and DELIBERATELY left admin.application.default_admin_role_code NULL for
-- ROOT ("so the four required application administrator roles all exist without disturbing that identity").
-- The requirement now is the opposite -- every selected application, the Administration Hub included, gets its
-- configured administrator role granted automatically -- and resolving it from this one column keeps the
-- workflow free of hard-coded role names.
--
-- WHAT IT GRANTS, measured against live on 2026-09-25: DTS_CORE_ADMIN = FULL_ACCESS on 24 interfaces, SIX MORE
-- than ORG_ADMIN: APPLICATIONS, APPLICATION_MODULES, APPLICATION_INTERFACES, PRIVILEGES, ROLE_INTERFACES,
-- USER_CREATION_REQUESTS. The first four are platform-catalogue screens. They become VISIBLE to a tenant
-- administrator; they do not become WRITABLE: every INSERT/UPDATE/DELETE policy on application,
-- application_module, application_interface and privilege requires admin.fn_is_confirmed_administrator() in
-- ADDITION to the interface privilege (checked in pg_policies). The rehearsal matrix asserts that explicitly.
-- EXISTING organizations are NOT backfilled: their administrators keep exactly the access they have.
-- (admin.fn_provisioning_diagnostics will therefore warn about them, accurately.) To give one of them the
-- hub role, a platform administrator uses fn_grant_application_admin_access for that organization.
update admin.application
   set default_admin_role_code = 'DTS_CORE_ADMIN'
 where application_code = 'ROOT'
   and default_admin_role_code is null;

-- ============================================================================================
-- PART B: INTERNAL HELPERS (postgres-only; see PART G)
-- ============================================================================================

-- B.1 admin.fn_create_login_profile -- the ONE place a login's compatibility profile and membership are made.
-- Idempotent: if a profile already exists for this Auth identity it is reused, and the membership is created
-- or re-activated, never duplicated. Both halves of the identity pair (legacy user_id, auth_user_id) are
-- written from the same source in the same statement, so the pair-integrity trigger is always satisfied.
create or replace function admin.fn_create_login_profile(
  p_auth_user_id uuid,
  p_organization_id bigint,
  p_login_email text,
  p_invitation_email text,
  p_work_email text,
  p_display_name text,
  p_first_name text,
  p_last_name text,
  p_phone text,
  p_account_state text default 'ACTIVE'
)
returns bigint
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_email   text := lower(btrim(coalesce(p_login_email, '')));
  v_user_id bigint;
  v_home    bigint;
  v_actor   bigint := admin.fn_legacy_user_id_for(auth.uid());
begin
  if p_auth_user_id is null or p_organization_id is null then
    raise exception 'A login identity and an organization are required.';
  end if;
  if v_email = '' then
    raise exception 'A login email is required.';
  end if;
  if coalesce(btrim(p_display_name), '') = '' then
    raise exception 'A display name is required.';
  end if;
  if p_account_state not in ('ACTIVE', 'PENDING_ACTIVATION') then
    raise exception 'Unsupported account state %.', p_account_state;
  end if;
  if not admin.fn_auth_user_is_active(p_auth_user_id) then
    raise exception 'The login identity is not an active account.';
  end if;
  -- The identity must BE the one for this login email. This is what stops a caller from binding a profile
  -- (and its roles) to somebody else's Auth account by supplying a uuid.
  if not exists (select 1 from auth.users u where u.id = p_auth_user_id and lower(u.email) = v_email) then
    raise exception 'The login identity does not match the login email.';
  end if;

  select au.user_id, au.organization_id into v_user_id, v_home
  from admin.app_user au where au.auth_user_id = p_auth_user_id;

  if v_user_id is null then
    if exists (select 1 from admin.app_user au where lower(au.email) = v_email) then
      raise exception 'An app user with the email % already exists.', v_email;
    end if;
    v_user_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
    v_home := p_organization_id;
    -- organization_id, auth_user_id and (below) the primary membership all exist in THIS transaction, so the
    -- deferred primary-organization consistency trigger is satisfied at commit; there is never a moment when
    -- an app_user with an organization has no Auth identity or no membership.
    insert into admin.app_user (
      user_id, user_code, auth_user_id, organization_id, email, invitation_email, work_email,
      display_name, first_name, last_name, phone, status, account_state, created_by_user_id, activated_at
    ) overriding system value values (
      v_user_id, 'USR' || lpad(v_user_id::text, 6, '0'), p_auth_user_id, p_organization_id, v_email,
      nullif(lower(btrim(coalesce(p_invitation_email, ''))), ''),
      nullif(lower(btrim(coalesce(p_work_email, ''))), ''),
      btrim(p_display_name),
      nullif(btrim(coalesce(p_first_name, '')), ''), nullif(btrim(coalesce(p_last_name, '')), ''),
      nullif(btrim(coalesce(p_phone, '')), ''), true, p_account_state, v_actor,
      case when p_account_state = 'ACTIVE' then now() end
    );
  end if;

  insert into admin.user_organization as uo (user_id, auth_user_id, organization_id, is_primary, status)
  values (v_user_id, p_auth_user_id, p_organization_id, v_home is not distinct from p_organization_id, true)
  on conflict (user_id, organization_id) do update set status = true
  where uo.status is distinct from true;

  return v_user_id;
end;
$function$;

-- B.2 admin.fn_ensure_organization_application -- idempotent per-application provisioning, bounded by the
-- parent's own entitlement exactly as fn_provision_organization bounds it at creation. Used only on the
-- RESUME path of the setup workflow (the first run provisions through fn_provision_organization).
create or replace function admin.fn_ensure_organization_application(p_organization_id bigint, p_application_id bigint)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_parent bigint;
begin
  select o.parent_organization_id into v_parent from admin.organization o where o.organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % is unknown.', p_organization_id;
  end if;
  if exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true
  ) then
    return;
  end if;
  if v_parent is null or not admin.fn_effective_organization_application(v_parent, p_application_id) then
    raise exception 'The parent organization is not entitled to one or more of the requested applications.';
  end if;
  update admin.organization_application
     set status = true, updated_at = now(), updated_by = auth.uid()
   where organization_id = p_organization_id and application_id = p_application_id;
  if not found then
    insert into admin.organization_application (organization_id, application_id, status, provisioned_at, provisioned_by, created_by, updated_by)
    values (p_organization_id, p_application_id, true, now(), auth.uid(), auth.uid(), auth.uid());
  end if;
end;
$function$;

-- B.3 wfo.fn_create_employee_record -- the ONE place an employee row is inserted by a provisioning workflow.
-- The organization is an ARGUMENT here and the caller of THIS function has already been authorized for it;
-- it is postgres-only and never reachable from a client. employee_number is NEVER supplied (the trigger
-- generates it). Job/department/manager HISTORY is written by trigger wfo.fn_wfo_employee_sync_history on
-- insert, so it is deliberately not written again here. Idempotent per (organization, login).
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
    employment_type, employment_status, hire_date, work_location
  ) values (
    p_organization_id, p_app_user_id, p_auth_user_id,
    btrim(p_employee ->> 'first_name'), nullif(btrim(coalesce(p_employee ->> 'middle_name', '')), ''),
    btrim(p_employee ->> 'last_name'), nullif(btrim(coalesce(p_employee ->> 'preferred_name', '')), ''),
    btrim(p_employee ->> 'work_email'), nullif(btrim(coalesce(p_employee ->> 'work_phone', '')), ''),
    nullif(btrim(coalesce(p_employee ->> 'title', '')), ''),
    nullif(p_employee ->> 'department_id', '')::uuid, nullif(p_employee ->> 'job_id', '')::uuid,
    nullif(p_employee ->> 'manager_employee_id', '')::uuid,
    v_type, v_status, (p_employee ->> 'hire_date')::date,
    nullif(btrim(coalesce(p_employee ->> 'work_location', '')), '')
  ) returning employee_id into v_id;

  return v_id;
end;
$function$;

-- ============================================================================================
-- PART C: ORGANIZATION SETUP -- one authorized, transactional, idempotent workflow
-- ============================================================================================
-- Called by the onboard-organization Edge Function with the CALLER'S JWT, after the Edge Function has created
-- (or, on a repeat, located) the administrator's Auth user. Authorization is admin.fn_can_create_organization
-- on the requested parent -- the same oracle fn_provision_organization and the Organization Hub button use.
--
-- payload = {
--   "organization": {parent_organization_id, code, name, type, country_id, state_id, city_id, time_zone,
--                    currency_code, currency_symbol},
--   "application_ids": [ ...optional extras; the Administration Hub is ALWAYS added... ],
--   "admin": {auth_user_id, login_email, invitation_email, display_name, first_name, last_name, phone,
--             employee: {first_name, middle_name, last_name, preferred_name, work_email, work_phone, title,
--                        employment_type, employment_status, hire_date, work_location}}
-- }
--
-- IDEMPOTENCY WITHOUT A NEW TABLE. A first run either commits everything or nothing (one transaction). A
-- REPEAT is recognised by natural keys: the organization code already exists, under the same parent, and this
-- same login already holds ORG_ADMIN in it. A repeat then re-runs every step as an "ensure", each of which is a
-- no-op when its result already exists (fn_assign_access skips existing rows; the profile/membership/employee
-- helpers return what exists; grant audit rows are written only when rows were actually created). Any other
-- collision on the code is refused as a duplicate.
create or replace function admin.fn_complete_organization_setup(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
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
  v_user       bigint;
  v_role       bigint;
  v_assign     jsonb;
  v_rows       integer;
  v_emp        uuid;
  v_emp_number text;
  v_apps_out   jsonb;
  v_actor      bigint;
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
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  if v_code = '' or coalesce(btrim(v_org_json ->> 'name'), '') = '' then
    raise exception 'Organization code and name are required.' using errcode = '23514';
  end if;
  if v_auth is null or v_login = '' or coalesce(btrim(v_admin ->> 'display_name'), '') = '' then
    raise exception 'The administrator''s login identity, login email and display name are required.' using errcode = '23514';
  end if;
  if v_employee is null then
    raise exception 'The administrator''s employee details are required.' using errcode = '23514';
  end if;

  -- The Administration Hub is mandatory for every operating organization. Resolved by application_code, never
  -- by a literal id, and added to whatever else was selected.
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

  -- The Auth identity must be the administrator's: same email, a live account.
  if not exists (select 1 from auth.users u where u.id = v_auth and lower(u.email) = v_login and u.deleted_at is null) then
    raise exception 'The administrator''s login identity does not match the login email.';
  end if;

  -- ── 1. ORGANIZATION (create, or recognise a completed earlier run of this same setup) ──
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
    -- ⚠️ A FIRST RUN REQUIRES A FRESH LOGIN. An Auth identity that already has a profile belongs to somebody
    --    else's account (possibly in another tenant); accepting it here would let whoever creates an organization
    --    name any existing user -- by typing their email -- as its Organization Administrator. Reuse of an existing
    --    identity is legitimate ONLY for a repeat of THIS setup, which the branch above recognises by its natural
    --    keys (same code, same parent, this login already ORG_ADMIN there).
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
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

  -- ── 2. LOGIN PROFILE + ACTIVE PRIMARY MEMBERSHIP (Auth UUID and legacy id written together) ──
  v_user := admin.fn_create_login_profile(
    v_auth, v_org, v_login, v_admin ->> 'invitation_email', v_employee ->> 'work_email',
    v_admin ->> 'display_name', v_admin ->> 'first_name', v_admin ->> 'last_name', v_admin ->> 'phone', 'ACTIVE'
  );

  -- ── 3. ORG_ADMIN, through the one materialization routine ──
  select r.role_id into v_role from admin.role r where r.role_code = 'ORG_ADMIN' and r.organization_id is null and r.status = true;
  if v_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;
  v_assign := admin.fn_assign_access(array[v_user], array[v_org], v_role);
  v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
  if v_rows > 0 then
    insert into admin.access_change_audit
      (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
       previous_role_ids, resulting_role_ids, rows_created)
    values ('ASSIGN', v_actor, v_user, v_caller, v_auth, v_org, v_role, '{}', array[v_role], v_rows);
  end if;
  if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_role and ur.status = true) then
    raise exception 'The Organization Administrator role could not be granted.';
  end if;

  -- ── 4. EVERY SELECTED APPLICATION'S CONFIGURED ADMINISTRATOR ROLE, with its full interface set ──
  -- fn_grant_application_admin_access_core resolves the role from admin.application.default_admin_role_code,
  -- enables it for the organization, and materializes it for every active Organization Admin. It authorizes
  -- its caller itself (fn_can_create_organization on the parent) and audits only when rows were created.
  foreach v_app in array v_apps loop
    perform admin.fn_grant_application_admin_access_core(v_org, v_app);
  end loop;

  -- ── 5. THE ADMINISTRATOR'S WORKFORCE EMPLOYEE, keyed by the Auth UUID ──
  v_emp := wfo.fn_create_employee_record(
    v_org, v_auth, v_user,
    v_employee || jsonb_build_object('work_email', coalesce(nullif(btrim(v_employee ->> 'work_email'), ''), v_login))
  );
  select e.employee_number into v_emp_number from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── 6. VERIFY, then report. A configured administrator role that did not materialize fails the WHOLE
  --      transaction: an administrator who silently lacks an application they selected is worse than an error. ──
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

-- ============================================================================================
-- PART D: WORKFORCE EMPLOYEE PROVISIONING
-- ============================================================================================

-- D.1 wfo.fn_can_provision_employee -- the pre-flight the Edge Function runs on the caller's JWT BEFORE it mints
-- an Auth user. Same checks, same organization (the caller's ACTIVE one), as the transaction itself.
create or replace function wfo.fn_can_provision_employee(p_with_login boolean default false)
returns boolean
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if v_org is null or auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    return false;
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    return false;
  end if;
  if coalesce(p_with_login, false) then
    return admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'CREATE')
       and admin.fn_can_manage_user_organization(v_org, 'CREATE');
  end if;
  return true;
end;
$function$;

-- D.2 wfo.fn_eligible_logins_for_employee -- "Available Users to Convert". Keyed by the AUTH UUID; returns no
-- legacy id. Eligible = an active member of the caller's ACTIVE organization, an active account, and no employee
-- record (of any status) already bound to that login here.
create or replace function wfo.fn_eligible_logins_for_employee(p_search text default null)
returns table (auth_user_id uuid, display_name text, login_email text, first_name text, last_name text)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if v_org is null then
    raise exception 'No active organization for the current session.';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    raise exception 'You are not authorized to create employees in this organization.' using errcode = '42501';
  end if;
  return query
  select au.auth_user_id, au.display_name::text, au.email::text, au.first_name::text, au.last_name::text
  from admin.app_user au
  where au.auth_user_id is not null
    and exists (select 1 from admin.user_organization uo where uo.auth_user_id = au.auth_user_id and uo.organization_id = v_org and uo.status = true)
    and admin.fn_auth_user_is_active(au.auth_user_id)
    and not exists (select 1 from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id = au.auth_user_id)
    and (p_search is null or btrim(p_search) = '' or au.display_name ilike '%' || btrim(p_search) || '%' or au.email ilike '%' || btrim(p_search) || '%')
  order by au.display_name
  limit 25;
end;
$function$;

-- D.3 wfo.fn_provision_employee -- Employee + (optionally) Login + Access, one transaction.
--
-- payload = {
--   "employee": {first_name, middle_name, last_name, preferred_name, work_email, work_phone, title, department_id,
--                job_id, manager_employee_id, employment_type, employment_status, hire_date, work_location},
--   "login":  {"mode": "none" | "new" | "existing", "auth_user_id": uuid, "login_email": text},
--   "access": [ {"application_id": n, "role_id": n}, ... ]
-- }
--
-- ⚠️ THE ORGANIZATION IS NEVER IN THE PAYLOAD. It is the caller's ACTIVE organization, derived server-side, so a
--    crafted request cannot provision into another one. Every application must be effectively provisioned to it,
--    and every role must be a global template or owned by it, active for the application and enabled for it.
-- ⚠️ "existing" NEVER creates an Auth user and never touches Auth: it retains the given login's UUID, and the
--    login must already be an ACTIVE MEMBER of this organization. "new" expects the Edge Function to have created
--    the Auth user (fn_can_provision_employee first, cleanup on failure, recovery email only after success).
-- ⚠️ "none" creates the employee ONLY: auth_user_id stays null and no profile, membership or role is created.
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

-- ============================================================================================
-- PART E: REQUEST PROVISIONING -- Auth user first, then ONE transaction
-- ============================================================================================
-- THE ORDER (approved): 1 request submitted without an Auth user; 2 an authorized administrator approves it;
-- 3 the provision-app-user Edge Function creates the Auth user; 4 that same server-side workflow calls THIS RPC
-- with the administrator's JWT; 5 this RPC creates the profile (with its Auth UUID), the ACTIVE PRIMARY
-- membership, any further memberships, the requested roles, links the requesting employee, and only then marks
-- the request Provisioned; 6 the Edge Function sends the invitation AFTER this commits.
--
-- ⚠️ NEVER an app_user with an organization_id before its Auth UUID and primary membership exist -- they are
--    written together, here, and a failure at ANY step (membership, role, employee) raises and rolls the whole
--    thing back: no app_user, membership, employee link or partial grant survives. The one thing outside the
--    database, the Auth user, is deleted by the Edge Function when this raises.
-- ⚠️ THE LOGIN EMAIL RULE IS UNCHANGED from live: the request's work email if given, else its personal email.
--    (The D1 "personal address never becomes a login" model was never implemented by any live function; this
--    is reported, not changed.) The personal email is stored as invitation_email (delivery only).
-- ⚠️ This is the only EMPLOYEE step a request performs: it LINKS an existing employee when the request came
--    from wfo.fn_request_employee_login. A request carries no hire data, so it cannot CREATE an employee.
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

-- The client-callable one-argument form is RETIRED, not dropped: replaced in place so its existing ACL and
-- the rollback story stay simple. It creates nothing and says why.
create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
begin
  raise exception 'Provisioning from a request now runs through the provision-app-user Edge Function, which creates the login identity first. This form is retired.'
    using errcode = '0A000';
end;
$function$;

-- ============================================================================================
-- PART G: EXPLICIT REVOKE / GRANT for every function this migration introduces, and post-conditions
-- ============================================================================================
-- Postgres-only internals: reachable only from the SECURITY DEFINER workflows above.
revoke all on function admin.fn_create_login_profile(uuid, bigint, text, text, text, text, text, text, text, text) from public, anon, authenticated, service_role;
revoke all on function admin.fn_ensure_organization_application(bigint, bigint)                                    from public, anon, authenticated, service_role;
revoke all on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb)                                  from public, anon, authenticated, service_role;
grant  execute on function admin.fn_create_login_profile(uuid, bigint, text, text, text, text, text, text, text, text) to postgres;
grant  execute on function admin.fn_ensure_organization_application(bigint, bigint)                                    to postgres;
grant  execute on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb)                                  to postgres;

-- Called with the CALLER'S JWT (role authenticated) by the Edge Functions and the browser; each authorizes its
-- caller inside. service_role has no reason to call them: a service-role call has no auth.uid() to authorize.
revoke all on function admin.fn_complete_organization_setup(jsonb)                     from public, anon, authenticated, service_role;
revoke all on function admin.fn_provision_app_user_from_request(bigint, uuid)          from public, anon, authenticated, service_role;
revoke all on function wfo.fn_can_provision_employee(boolean)                          from public, anon, authenticated, service_role;
revoke all on function wfo.fn_eligible_logins_for_employee(text)                       from public, anon, authenticated, service_role;
revoke all on function wfo.fn_provision_employee(jsonb)                                from public, anon, authenticated, service_role;
grant  execute on function admin.fn_complete_organization_setup(jsonb)                 to authenticated, postgres;
grant  execute on function admin.fn_provision_app_user_from_request(bigint, uuid)      to authenticated, postgres;
grant  execute on function wfo.fn_can_provision_employee(boolean)                      to authenticated, postgres;
grant  execute on function wfo.fn_eligible_logins_for_employee(text)                   to authenticated, postgres;
grant  execute on function wfo.fn_provision_employee(jsonb)                            to authenticated, postgres;

do $$
declare
  v_fn text;
  v_role text;
begin
  foreach v_fn in array array[
    'admin.fn_create_login_profile(uuid,bigint,text,text,text,text,text,text,text,text)',
    'admin.fn_ensure_organization_application(bigint,bigint)',
    'wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)'
  ] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn::regprocedure, 'EXECUTE') then
        raise exception 'Post-condition failed: role % can EXECUTE the internal helper %.', v_role, v_fn;
      end if;
    end loop;
  end loop;

  foreach v_fn in array array[
    'admin.fn_complete_organization_setup(jsonb)',
    'admin.fn_provision_app_user_from_request(bigint,uuid)',
    'wfo.fn_can_provision_employee(boolean)',
    'wfo.fn_eligible_logins_for_employee(text)',
    'wfo.fn_provision_employee(jsonb)'
  ] loop
    if has_function_privilege('anon', v_fn::regprocedure, 'EXECUTE') or has_function_privilege('service_role', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: anon or service_role can EXECUTE %.', v_fn;
    end if;
    if not has_function_privilege('authenticated', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: authenticated cannot EXECUTE %.', v_fn;
    end if;
  end loop;

  if not exists (select 1 from admin.application where application_code = 'ROOT' and default_admin_role_code = 'DTS_CORE_ADMIN') then
    raise exception 'Post-condition failed: the Administration Hub is not wired to DTS_CORE_ADMIN.';
  end if;
end $$;

commit;

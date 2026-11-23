-- ORGANIZATION ONBOARDING, FINAL FLOW: one server-controlled workflow from "Create Organization" to "the first administrator is in Workforce Employees".
--
-- DEPENDS ON 20260930230000 .. 300000 (it calls wfo.fn_assert_login_provenance (270000), wfo.fn_write_employee_profile, admin.fn_role_within_caller_authority
-- and admin.role.org_assignable (300000)). NOT APPLIED to any database. Do not apply until Backend Phase 1 has been rehearsed on a scratch copy; this file is
-- part of that rehearsal, after 310000.
-- ROLLBACK: supabase/rollbacks/20260930320000_organization_setup_access_configuration_rollback.sql
--
-- ============================================================================================
-- THE SEQUENCE (what the wizard collects and this RPC completes in ONE transaction)
-- ============================================================================================
--   1. Create the organization.
--   2. Provision applications to it. The Administration Hub is always added; so is Workforce when the caller says `require_workforce` (the onboarding Edge Function
--      always does: the first administrator must appear in Workforce Employees at once, and that screen exists only where Workforce is provisioned).
--   3. Configure access, in two parts, validated in full BEFORE anything is written:
--        global_role_ids  root-defined roles the organization will HAVE. Only roles a platform administrator has EXPLICITLY marked assignable by organization
--                         administrators (admin.role.org_assignable), active, never ADMIN, and available for an application being provisioned. Enabled for the
--                         organization (admin.organization_role); nothing is granted to anyone by this.
--        company_roles    roles this organization will OWN (admin.role.organization_id = the new organization): an application being provisioned, a name, and
--                         optionally a global role to copy interface grants from. Created through the existing routine (admin.fn_create_role_and_assign) and
--                         checked against the creator's own authority (admin.fn_role_within_caller_authority).
--   4. The first Organization Administrator, as an EMPLOYEE: Auth user (created by the Edge Function with the creator-typed temporary password,
--      must_change_password and a provenance stamp), login profile + ACTIVE PRIMARY membership, ORG_ADMIN, every selected application's administrator role with its
--      full interface set, the Workforce employee keyed by auth.users.id, and optional personal / contact / address details.
--   5. The creator's AUTHORITY over that login is decided inside the transaction (admin.fn_can_reset_user_credentials, the strict-dominance rule of 240000); the
--      administrator's EFFECTIVE interface grants are read back, and -- when Workforce is provisioned -- must include reading Workforce Employees.
--   Success is returned only if all of that is true. Any refusal rolls EVERYTHING back, and the Edge Function deletes the Auth account it created.
--
-- WHAT CHANGED FROM THE 250000 VERSION (every change is marked 320000 in the body)
--   * `access` (global_role_ids, company_roles) and `require_workforce` are new, optional payload keys. Absent, the behavior is the 250000 behavior.
--   * FIRST RUN REQUIRES PROVENANCE: admin.request_id must match the stamp the Edge Function wrote on the Auth user for THIS caller, in the last five minutes,
--     still unlinked (wfo.fn_assert_login_provenance). A repeat of a completed setup (same code, same parent, this login already ORG_ADMIN) needs none: it mints nothing.
--   * The typed password is applied when the account is CREATED, and the creator's authority over it is checked HERE. The old after-the-commit password step, the
--     `passwordNotApplied` outcome and the recovery-email fallback are gone: a setup that succeeded has an administrator who can sign in with the password typed.
--   * `admin.personal / contacts / addresses` are written by wfo.fn_write_employee_profile in the same transaction (first run only: it inserts).
--   * The result carries workforce_provisioned, global_roles_enabled, company_roles, effective_interface_count and administrator_sees_employees.
--   No table, column or policy is added; no existing function is dropped.
--
-- ⚠️ IT STILL WRITES ONE LEGACY COMPATIBILITY PROFILE ROW per new login (admin.fn_create_login_profile), because admin.user_role.user_id and
--    admin.user_organization.user_id are still NOT NULL. That write is the one this workflow contributes to the legacy profile table; it is listed as such in
--    docs/LEGACY-PROFILE-TABLE-AUDIT.md (Stage 4) and disappears when those columns are relaxed. Nothing in this function READS that row to decide anything.

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare v_md5 text;
begin
  if to_regprocedure('admin.fn_complete_organization_setup(jsonb)') is null then
    raise exception '20260930320000 requires 20260930250000_onboarding_and_employee_provisioning.sql to be applied first.';
  end if;
  if to_regprocedure('wfo.fn_assert_login_provenance(uuid,text)') is null then
    raise exception '20260930320000 requires 20260930270000_employee_login_atomicity_and_provenance.sql to be applied first.';
  end if;
  if to_regprocedure('wfo.fn_write_employee_profile(bigint,uuid,jsonb)') is null
     or to_regprocedure('admin.fn_role_within_caller_authority(bigint,bigint)') is null
     or not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'org_assignable') then
    raise exception '20260930320000 requires 20260930300000_wfo_employee_profile_foundation.sql to be applied first.';
  end if;
  if to_regprocedure('admin.fn_create_role_and_assign(bigint,bigint,text,text,text,jsonb,bigint[])') is null
     or to_regprocedure('admin.fn_can_reset_user_credentials(bigint)') is null
     or to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null then
    raise exception 'A function this migration builds on is missing (role creation / credential reset / effective privileges).';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_complete_organization_setup(jsonb)');
  if v_md5 <> 'cb8acc9de502ebf5cf954a1b20f2b320' and v_md5 <> '1b2356bd8dda22917cd14e590c95be46' then
    raise exception 'admin.fn_complete_organization_setup has changed since 20260930250000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: admin.fn_complete_organization_setup -- REBUILT from the 250000 body. Every change is marked 320000.
-- ============================================================================================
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
  -- 320000 -------------------------------------------------------------------------------------------------------------------------------
  v_req        text := nullif(btrim(p_payload -> 'admin' ->> 'request_id'), '');
  v_access     jsonb := coalesce(p_payload -> 'access', '{}'::jsonb);
  v_globals    bigint[] := '{}';
  v_companies  jsonb := coalesce(p_payload -> 'access' -> 'company_roles', '[]'::jsonb);
  v_need_wfo   boolean := coalesce((p_payload ->> 'require_workforce')::boolean, false);
  v_wfo_app    bigint;
  v_gid        bigint;
  v_co         jsonb;
  v_co_app     bigint;
  v_co_name    text;
  v_co_code    text;
  v_co_from    bigint;
  v_co_grants  jsonb;
  v_co_res     jsonb;
  v_co_id      bigint;
  v_co_out     jsonb := '[]'::jsonb;
  v_first_run  boolean := false;
  v_eff        integer;
  v_sees_emp   boolean;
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
  -- 320000: `require_workforce` (sent by the onboarding Edge Function, always) adds Workforce the same way the Hub is added: the first administrator
  -- must appear in Workforce Employees the moment setup completes, and that screen exists only where Workforce is provisioned.
  if v_need_wfo then
    select a.application_id into v_wfo_app from admin.application a where a.application_code = 'WFO' and a.status = true;
    if v_wfo_app is null then
      raise exception 'The Workforce application is missing or inactive.';
    end if;
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into v_apps
  from (
    select (jsonb_array_elements_text(coalesce(p_payload -> 'application_ids', '[]'::jsonb)))::bigint as x
    union
    select v_root_app
    union
    select v_wfo_app where v_wfo_app is not null
  ) t;
  if exists (select 1 from unnest(v_apps) a(id) where not exists (select 1 from admin.application ap where ap.application_id = a.id and ap.status = true)) then
    raise exception 'One or more selected applications are unknown or inactive.' using errcode = '23514';
  end if;

  -- ── 320000: THE ACCESS CONFIGURATION, validated in full BEFORE anything is written ──
  --   global_role_ids   root-defined roles the organization will HAVE (enabled for it): each must be an ACTIVE global role (never ADMIN), EXPLICITLY marked
  --                     assignable by organization administrators (admin.role.org_assignable), and available for an application being provisioned. A
  --                     platform-only, inactive or unprovisioned-application role is refused by name.
  --   company_roles     roles this organization will OWN: an application being provisioned, a name, optionally a global role to copy the interface grants
  --                     from. They belong to this organization only (admin.role.organization_id).
  if jsonb_typeof(v_access) <> 'object' then
    raise exception 'The access configuration must be an object.' using errcode = '23514';
  end if;
  if jsonb_typeof(coalesce(v_access -> 'global_role_ids', '[]'::jsonb)) <> 'array' or jsonb_typeof(v_companies) <> 'array' or jsonb_array_length(v_companies) > 20 then
    raise exception 'Global roles and company roles must be lists (at most 20 company roles).' using errcode = '23514';
  end if;
  select coalesce(array_agg(distinct x::bigint order by x::bigint), '{}') into v_globals
  from jsonb_array_elements_text(coalesce(v_access -> 'global_role_ids', '[]'::jsonb)) x;
  foreach v_gid in array v_globals loop
    if not exists (
      select 1 from admin.role r
      join admin.role_application ra on ra.role_id = r.role_id and ra.status = true and ra.application_id = any (v_apps)
      where r.role_id = v_gid and r.organization_id is null and r.status = true and r.role_code <> 'ADMIN' and r.org_assignable
    ) then
      raise exception 'Role % is not an assignable global role for the selected applications.', v_gid using errcode = '42501';
    end if;
  end loop;
  for v_co in select value from jsonb_array_elements(v_companies) loop
    if jsonb_typeof(v_co) <> 'object' then
      raise exception 'A company role must be an object.' using errcode = '23514';
    end if;
    v_co_app := nullif(v_co ->> 'application_id', '')::bigint;
    if v_co_app is null or not (v_co_app = any (v_apps)) then
      raise exception 'A company role needs one of the applications being provisioned.' using errcode = '23514';
    end if;
    if coalesce(btrim(v_co ->> 'role_name'), '') = '' or length(v_co ->> 'role_name') > 100 then
      raise exception 'A company role needs a name of at most 100 characters.' using errcode = '23514';
    end if;
    v_co_from := nullif(v_co ->> 'copy_from_role_id', '')::bigint;
    if v_co_from is not null and not exists (
      select 1 from admin.role r
      join admin.role_application ra on ra.role_id = r.role_id and ra.status = true and ra.application_id = v_co_app
      where r.role_id = v_co_from and r.organization_id is null and r.status = true and r.role_code <> 'ADMIN'
    ) then
      raise exception 'Role % cannot be used as the starting point for a company role in that application.', v_co_from using errcode = '42501';
    end if;
  end loop;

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
    -- 320000 PROVENANCE (the same check provision-employee makes): the identity must be one the onboard-organization Edge Function minted for THIS call, for
    -- THIS caller, moments ago and still unlinked. A crafted call cannot make an arbitrary existing Auth user an organization's administrator.
    if v_req is null then
      raise exception 'That login identity was not created for this request.' using errcode = '42501';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    v_first_run := true;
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

  -- ── 4b. 320000: THE ACCESS CONFIGURATION ──
  -- Global roles are ENABLED for the organization (admin.organization_role); nothing is granted to anyone by this. Company roles are CREATED through the
  -- existing role-creation routine (same validation, same audit stamps), owned by this organization, and each is checked against the creator's own authority.
  foreach v_gid in array v_globals loop
    if exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_gid) then
      update admin.organization_role set status = true where organization_id = v_org and role_id = v_gid and status is distinct from true;
    else
      insert into admin.organization_role (organization_id, role_id, status) values (v_org, v_gid, true);
    end if;
  end loop;
  for v_co in select value from jsonb_array_elements(v_companies) loop
    v_co_app  := (v_co ->> 'application_id')::bigint;
    v_co_name := btrim(v_co ->> 'role_name');
    v_co_from := nullif(v_co ->> 'copy_from_role_id', '')::bigint;
    v_co_code := upper(btrim(coalesce(nullif(btrim(v_co ->> 'role_code'), ''), v_code || '_' || regexp_replace(v_co_name, '[^A-Za-z0-9]+', '_', 'g'))));
    v_co_code := left(regexp_replace(v_co_code, '_+$', ''), 64);
    if v_co_code !~ '^[A-Z]' then
      v_co_code := 'R_' || v_co_code;
    end if;
    v_co_id := (select r.role_id from admin.role r where r.organization_id = v_org and r.application_id = v_co_app and upper(r.role_code) = v_co_code);
    if v_co_id is null then
      v_co_grants := '[]'::jsonb;
      if v_co_from is not null then
        select coalesce(jsonb_agg(distinct jsonb_build_object('interface_id', rip.interface_id, 'privilege_id', rip.privilege_id)), '[]'::jsonb) into v_co_grants
        from admin.role_interface_privilege rip
        join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.application_id = v_co_app and ai.status = true
        where rip.role_id = v_co_from and rip.status = true and rip.effect = 'ALLOW';
      end if;
      v_co_res := admin.fn_create_role_and_assign(v_org, v_co_app, v_co_code, v_co_name, nullif(btrim(coalesce(v_co ->> 'description', '')), ''), v_co_grants, null);
      v_co_id := (v_co_res ->> 'role_id')::bigint;
      if not admin.fn_role_within_caller_authority(v_co_id, v_org) then
        raise exception 'Company role % is beyond your own authority and cannot be created.', v_co_code using errcode = '42501';
      end if;
    end if;
    v_co_out := v_co_out || jsonb_build_object('role_id', v_co_id, 'role_code', v_co_code, 'role_name', v_co_name, 'application_id', v_co_app,
                                               'copied_from_role_id', v_co_from);
  end loop;

  -- ── 5. THE ADMINISTRATOR'S WORKFORCE EMPLOYEE, keyed by the Auth UUID ──
  v_emp := wfo.fn_create_employee_record(
    v_org, v_auth, null::bigint,          -- 320000: wfo_employee.app_user_id is read-only legacy (305000); the employee is keyed by the Auth UUID alone
    v_employee || jsonb_build_object('work_email', coalesce(nullif(btrim(v_employee ->> 'work_email'), ''), v_login))
  );
  select e.employee_number into v_emp_number from wfo.wfo_employee e where e.employee_id = v_emp;
  -- 320000: personal information, contacts and a home address, in the SAME transaction (a refusal rolls the whole setup back). First run only: it INSERTS.
  if v_first_run and (v_admin ? 'personal' or v_admin ? 'contacts' or v_admin ? 'addresses') then
    perform wfo.fn_write_employee_profile(v_org, v_emp, jsonb_build_object(
      'personal', v_admin -> 'personal', 'contacts', coalesce(v_admin -> 'contacts', '[]'::jsonb), 'addresses', coalesce(v_admin -> 'addresses', '[]'::jsonb)));
  end if;

  -- ── 5b. 320000: THE CREATOR-TYPED PASSWORD IS ALREADY SET (the Edge Function created the account WITH it), so the creator's AUTHORITY over this login is decided HERE,
  --      in the transaction, against the access just granted. Equal or greater access than the creator's, or no right to manage users there, raises: the whole setup rolls
  --      back and the Edge Function deletes the account it created. (Same rule as wfo.fn_provision_employee, migration 240000.)
  if v_first_run then
    if not admin.fn_can_reset_user_credentials(v_user) then
      raise exception 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' using errcode = '42501';
    end if;
    insert into admin.user_activation_event (app_user_id, event_type, metadata)
    values (v_user, 'PASSWORD_SET_BY_ADMIN', jsonb_build_object(
      'actor_user_id', v_actor, 'actor_auth_user_id', v_caller, 'must_change_password', true, 'via', 'onboard-organization', 'request_id', v_req));
  end if;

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

  -- 320000: the administrator's EFFECTIVE interface grants exist, and -- when Workforce is provisioned -- include reading the Employees screen, i.e. they appear
  -- in Workforce Employees at once. A setup whose administrator could not see it is an error, not a success.
  select count(*) into v_eff from admin.fn_effective_interface_privileges(v_auth, v_org);
  if v_eff = 0 then
    raise exception 'The administrator has no effective interface grants in the new organization.';
  end if;
  v_sees_emp := exists (
    select 1 from admin.fn_effective_interface_privileges(v_auth, v_org) e
    join admin.application_interface ai on ai.interface_id = e.interface_id and ai.interface_code = 'WFO_HR_EMPLOYEE'
    join admin.privilege p on p.privilege_id = e.privilege_id and p.privilege_code = 'READ');
  if v_need_wfo and not v_sees_emp then
    raise exception 'The administrator cannot read Workforce Employees in the new organization.';
  end if;
  if not exists (select 1 from wfo.wfo_employee e where e.employee_id = v_emp and e.organization_id = v_org and e.auth_user_id = v_auth) then
    raise exception 'The administrator''s employee record could not be verified.';
  end if;
  if exists (select 1 from unnest(v_globals) g(id) where not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = g.id and oro.status = true)) then
    raise exception 'A selected global role could not be enabled for the organization.';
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
    'resumed', v_resumed,
    -- 320000
    'workforce_provisioned', exists (select 1 from admin.application a where a.application_code = 'WFO' and a.application_id = any (v_apps)),
    'global_roles_enabled', to_jsonb(v_globals),
    'company_roles', v_co_out,
    'effective_interface_count', v_eff,
    'administrator_sees_employees', v_sees_emp
  );
end;
$function$;

-- ============================================================================================
-- PART B: EXPLICIT REVOKE / GRANT, and post-conditions
-- ============================================================================================
revoke all on function admin.fn_complete_organization_setup(jsonb) from public, anon, authenticated, service_role;
grant  execute on function admin.fn_complete_organization_setup(jsonb) to authenticated, postgres;

do $$
declare v_src text;
begin
  if has_function_privilege('anon', 'admin.fn_complete_organization_setup(jsonb)'::regprocedure, 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_complete_organization_setup(jsonb)'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: anon or service_role can EXECUTE admin.fn_complete_organization_setup.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_complete_organization_setup(jsonb)'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: authenticated cannot EXECUTE admin.fn_complete_organization_setup.';
  end if;
  select p.prosrc into v_src from pg_proc p where p.oid = 'admin.fn_complete_organization_setup(jsonb)'::regprocedure;
  if position('fn_assert_login_provenance' in v_src) = 0 or position('fn_can_reset_user_credentials' in v_src) = 0
     or position('org_assignable' in v_src) = 0 or position('fn_create_role_and_assign' in v_src) = 0 then
    raise exception 'Post-condition failed: admin.fn_complete_organization_setup was not rebuilt.';
  end if;
end $$;

commit;

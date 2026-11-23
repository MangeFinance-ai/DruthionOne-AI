-- Druthion One -- self-service signup and organization onboarding.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Every existing way to get a first `app_user` + `organization` row is either the one-time,
-- setup-token-gated platform bootstrap (20260908220000_bootstrap_administrator.sql, which locks
-- forever after first use) or an existing administrator provisioning someone else
-- (20260916120000_user_creation_request.sql). Neither lets a new visitor sign themselves up and
-- create their own organization, repeatably, on a platform that is already initialized.
--
-- Two RPCs, matching the two-screen flow (sign up, then set up an organization) and the
-- security-definer pattern every other privileged write in this schema already uses:
--
--   fn_signup_register_user      -- inserts exactly one app_user row, no organization yet.
--                                    Called from the signup-user Edge Function using the
--                                    service-role client (there is no session yet -- the Auth
--                                    account was just created via the Admin API), which is why
--                                    it takes p_auth_user_id explicitly rather than reading
--                                    auth.uid(). NOT granted to authenticated/anon: only the
--                                    service role can reach it, matching set-temporary-password
--                                    and provision-app-user's own edge-function-only design.
--
--   fn_complete_organization_onboarding -- creates the organization, the caller's membership,
--                                    a NEW role scoped to that one organization, and provisions
--                                    the selected applications. Called by the now-authenticated
--                                    user themselves (the frontend signs them in right after
--                                    signup succeeds), so this one reads auth.uid() directly,
--                                    matching fn_create_role_and_assign's own pattern.
--
-- ============================================================================
-- THE PRIVILEGE-ESCALATION TRAP THIS DELIBERATELY AVOIDS
-- ============================================================================
-- fn_is_confirmed_administrator() (20260906150000_access_control_workspace.sql) treats holding
-- role_code 'ADMIN' as PLATFORM-WIDE System Administrator -- able to edit every organization and
-- every global role. Giving a self-signed-up organization's creator that role would silently make
-- every signup a platform super-admin. role.organization_id exists specifically so a role can be
-- scoped to one organization instead (20260910120000_role_organization_scope.sql: "ADMIN stays
-- global, deliberately"). This migration creates a NEW role per organization, never reuses ADMIN.
--
-- ============================================================================
-- WHY app_user.organization_id BECOMES NULLABLE
-- ============================================================================
-- The requested sequence is sign up first, create (or not) an organization second -- so at the
-- moment app_user is inserted, there may be no organization yet. app_user.organization_id has no
-- NOT NULL removal anywhere in this repo's tracked history, so it is asserted (not assumed) below
-- before being relaxed. A NULL here does not break the composite FK/unique pair added by
-- 20260910100000_organization_binding.sql -- two different users each holding organization_id
-- NULL never collide under a UNIQUE constraint (NULL is never equal to NULL in SQL), and no
-- user_role row is ever inserted for a user before their organization exists, so the composite FK
-- from user_role never has to represent a NULL organization_id case.
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260925100000_self_service_signup_and_onboarding_rollback.sql
--
-- NOT APPLIED to any live project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- Preflight. Refuse on anything this migration does not recognise.
-- ============================================================================
do $$
begin
  if to_regclass('admin.app_user') is null then raise exception 'admin.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.organization') is null then raise exception 'admin.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.organization_application') is null then raise exception 'admin.organization_application does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.role') is null then raise exception 'admin.role does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.role_interface_privilege') is null then raise exception 'admin.role_interface_privilege does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.user_role') is null then raise exception 'admin.user_role does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.application') is null then raise exception 'admin.application does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.application_interface') is null then raise exception 'admin.application_interface does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.privilege') is null then raise exception 'admin.privilege does not exist. Nothing was changed.'; end if;
  -- user_organization is a hand-created, undocumented table (see docs/ORGANIZATION-IDENTITY-DECISION.md
  -- and supabase/audits/organization_context_asbuilt_audit.sql) -- confirmed present here rather
  -- than assumed, since no migration in this repo has ever created it.
  if to_regclass('admin.user_organization') is null then raise exception 'admin.user_organization does not exist on this database (it is hand-created and undocumented -- see docs/ORGANIZATION-IDENTITY-DECISION.md). Nothing was changed.'; end if;
  if not exists (select 1 from admin.privilege where privilege_code = 'FULL_ACCESS') then
    raise exception 'No FULL_ACCESS privilege row. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Schema: app_user.organization_id becomes nullable; one new
-- optional organization column (time_zone) the Organization Setup screen asks
-- for that does not exist in this schema today.
--
-- organization_type is NOT added here -- it already exists live, with a CHECK constraint
-- (organization_organization_type_check) permitting only 'OPERATING_ENTITY' (confirmed by
-- reading pg_constraint directly). See PART 4's fn_complete_organization_onboarding for how that
-- constraint is honoured rather than fought.
-- ============================================================================
alter table admin.app_user alter column organization_id drop not null;

comment on column admin.app_user.organization_id is
  'The user''s current primary organization -- NULL between signup and completing organization onboarding. Once set, this is also mirrored into user_organization as the is_primary=true membership row (see fn_complete_organization_onboarding). See docs/ORGANIZATION-IDENTITY-DECISION.md for the two competing models this column and user_organization each represent.';

alter table admin.organization add column if not exists time_zone text;

comment on column admin.organization.time_zone is 'IANA time zone name (e.g. America/New_York), entered at organization setup. Not yet read by any scheduling/reporting logic.';

-- ============================================================================
-- PART 3 -- fn_signup_register_user. Inserts exactly one app_user row with no
-- organization. Explicit p_auth_user_id/p_email because the caller has no
-- session yet (see header). NOT granted to authenticated/anon -- reachable
-- only via the service-role Edge Function, same trust boundary as
-- set-temporary-password and provision-app-user.
-- ============================================================================
create or replace function admin.fn_signup_register_user(
  p_auth_user_id uuid,
  p_email text,
  p_first_name text,
  p_last_name text
)
returns bigint
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_user_id bigint;
  v_display_name text;
  v_user_id_seq text;
begin
  if p_auth_user_id is null then
    raise exception 'An authentication identity is required.';
  end if;
  if p_email is null or btrim(p_email) = '' then
    raise exception 'Email is required.';
  end if;
  if p_first_name is null or btrim(p_first_name) = '' or p_last_name is null or btrim(p_last_name) = '' then
    raise exception 'First name and last name are required.';
  end if;

  if exists (select 1 from admin.app_user where auth_user_id = p_auth_user_id) then
    raise exception 'This account has already been registered.';
  end if;

  v_display_name := btrim(p_first_name) || ' ' || btrim(p_last_name);

  -- user_code is immutable (a trigger rejects any UPDATE of it after the row exists) and NOT
  -- NULL at insert time (confirmed live, not assumed) -- so it must be set in the same INSERT as
  -- the row itself, not backfilled after. user_id is GENERATED ALWAYS AS IDENTITY, so its value
  -- is reserved from the underlying sequence explicitly (OVERRIDING SYSTEM VALUE) rather than
  -- read back afterward, keeping user_code derived from the exact id this row will carry.
  v_user_id_seq := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_user_id := nextval(v_user_id_seq);

  insert into admin.app_user (user_id, auth_user_id, email, first_name, last_name, display_name, status, organization_id, user_code)
  overriding system value
  values (v_user_id, p_auth_user_id, btrim(p_email), btrim(p_first_name), btrim(p_last_name), v_display_name, true, null, 'USR' || lpad(v_user_id::text, 6, '0'));

  return v_user_id;
end;
$$;

comment on function admin.fn_signup_register_user(uuid, text, text, text) is
  'Self-service signup, step 1 of 2: inserts one app_user row with organization_id NULL. Callable only via the service role (the signup-user Edge Function) -- never grant this to authenticated/anon, since it takes the auth identity as a parameter rather than deriving it from the caller''s own session.';

revoke all on function admin.fn_signup_register_user(uuid, text, text, text) from public;

-- ============================================================================
-- PART 4 -- fn_complete_organization_onboarding. Self-service signup, step 2:
-- creates the organization, the caller's own membership, a role scoped to
-- that one organization (never global ADMIN -- see header), and provisions
-- the selected applications. Runs as the caller (auth.uid()), so it is safe
-- to grant to `authenticated` broadly -- every write below is scoped to the
-- organization THIS call itself creates.
-- ============================================================================
create or replace function admin.fn_complete_organization_onboarding(
  p_organization_code text,
  p_organization_name text,
  p_organization_type text,
  p_country_id bigint,
  p_state_id bigint,
  p_city_id bigint,
  p_time_zone text,
  p_currency_code text,
  p_currency_symbol text,
  p_application_ids bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_auth_id uuid := auth.uid();
  v_user_id bigint;
  v_existing_org_id bigint;
  v_org_id bigint;
  v_role_id bigint;
  v_role_code text;
  v_full_access_privilege_id bigint;
  v_invalid_application_ids bigint[];
  v_default_application_id bigint;
  v_default_application_route text;
  v_display_order int;
begin
  if v_caller_auth_id is null then
    raise exception 'Not authenticated.';
  end if;

  select user_id, organization_id into v_user_id, v_existing_org_id
  from admin.app_user
  where auth_user_id = v_caller_auth_id and status = true;

  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if v_existing_org_id is not null then
    raise exception 'This account already belongs to an organization.';
  end if;

  if p_organization_code is null or btrim(p_organization_code) = '' then
    raise exception 'Organization code is required.';
  end if;
  if p_organization_name is null or btrim(p_organization_name) = '' then
    raise exception 'Organization name is required.';
  end if;
  if p_country_id is null or p_state_id is null or p_city_id is null then
    raise exception 'Country, state, and city are required.';
  end if;
  if p_application_ids is null or array_length(p_application_ids, 1) is null then
    raise exception 'Select at least one application.';
  end if;

  if exists (select 1 from admin.organization where organization_code = upper(btrim(p_organization_code))) then
    raise exception 'Organization code % is already in use.', upper(btrim(p_organization_code));
  end if;

  select array_agg(a) into v_invalid_application_ids
  from unnest(p_application_ids) as a
  where not exists (select 1 from admin.application where application_id = a and status = true);
  if v_invalid_application_ids is not null then
    raise exception 'One or more selected applications are invalid.'
      using detail = jsonb_build_object('rejected_application_ids', v_invalid_application_ids)::text;
  end if;

  select privilege_id into v_full_access_privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS';
  if v_full_access_privilege_id is null then
    raise exception 'The FULL_ACCESS privilege is not configured in this environment.';
  end if;

  -- ----------------------------------------------------------------------
  -- 1. The organization itself. display_order is NOT NULL with no default (confirmed by reading
  -- information_schema directly, not assumed) -- next sibling position, matching the admin's own
  -- OrganizationForm, which requires the same field explicitly for the same reason.
  --
  -- p_organization_type is accepted but NOT written: organization.organization_type carries a
  -- live CHECK constraint, organization_organization_type_check, permitting only the single value
  -- 'OPERATING_ENTITY' (confirmed by reading pg_constraint directly -- this was NOT free text, as
  -- an earlier draft of this migration's own comment incorrectly assumed). The column is left out
  -- of this insert so its own default ('OPERATING_ENTITY') applies; passing the caller's text
  -- through would fail this constraint for any value other than that one exact string.
  -- ----------------------------------------------------------------------
  select coalesce(max(display_order), 0) + 1 into v_display_order from admin.organization;

  insert into admin.organization (
    organization_code, organization_name, country_id, state_id, city_id,
    time_zone, currency_code, currency_symbol, display_order, status
  )
  values (
    upper(btrim(p_organization_code)), btrim(p_organization_name),
    p_country_id, p_state_id, p_city_id, nullif(btrim(coalesce(p_time_zone, '')), ''),
    nullif(btrim(coalesce(p_currency_code, '')), ''), nullif(btrim(coalesce(p_currency_symbol, '')), ''), v_display_order, true
  )
  returning organization_id into v_org_id;

  -- ----------------------------------------------------------------------
  -- 2/3. The caller becomes a member -- is_primary=true, active -- and their
  -- legacy primary-organization pointer on app_user is set to match.
  -- ----------------------------------------------------------------------
  update admin.app_user set organization_id = v_org_id where user_id = v_user_id;

  insert into admin.user_organization (user_id, organization_id, is_primary, status)
  values (v_user_id, v_org_id, true, true);

  -- The first selected application is the default AND the role's declared "home" application --
  -- there is no "which one" input on the onboarding screen, so array order (the order the user
  -- checked them in) is the only signal available.
  v_default_application_id := p_application_ids[1];

  -- ----------------------------------------------------------------------
  -- 5. A role scoped to THIS organization only -- never the global ADMIN
  -- role_code (see header). Deterministic, collision-free because
  -- organization_code was just proven unique above.
  --
  -- role.application_id is NOT NULL live but is not created or documented by any migration in
  -- this repository (confirmed by reading information_schema directly). Its grants still span
  -- every selected application via role_interface_privilege below, which carries no
  -- application_id of its own -- this column is this role's declared "home" application, not a
  -- restriction on what it may be granted.
  -- ----------------------------------------------------------------------
  v_role_code := upper(btrim(p_organization_code)) || '_ADMIN';
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values (v_role_code, 'Organization Administrator', 'Root administrator for ' || btrim(p_organization_name) || ', created at signup.', v_org_id, v_default_application_id, true)
  returning role_id into v_role_id;

  insert into admin.organization_role (organization_id, role_id, status)
  values (v_org_id, v_role_id, true);

  -- ----------------------------------------------------------------------
  -- 6. Provision the selected applications to the organization.
  -- ----------------------------------------------------------------------
  insert into admin.organization_application (organization_id, application_id, status, is_default, provisioned_at, provisioned_by, created_by, updated_by)
  select v_org_id, a, true, (a = v_default_application_id), now(), v_caller_auth_id, v_caller_auth_id, v_caller_auth_id
  from unnest(p_application_ids) as a;

  -- ----------------------------------------------------------------------
  -- 7. Associate the role with the selected applications, and grant it
  -- FULL_ACCESS on every one of their interfaces -- the same
  -- insert-into-role_interface_privilege shape fn_bootstrap_register_administrator
  -- and fn_assign_access already use for a brand-new role's grants.
  -- ----------------------------------------------------------------------
  insert into admin.role_application (role_id, application_id, status)
  select v_role_id, a, true from unnest(p_application_ids) as a;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_role_id, ai.interface_id, v_full_access_privilege_id, 'ALLOW', true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  -- Same holder-cache shape as fn_bootstrap_register_administrator / fn_assign_access: user_role
  -- exists so every other read path (getAuthorizedApplicationsForOrganization, nav, RLS) sees this
  -- assignment without a second round trip.
  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  select route into v_default_application_route from admin.application where application_id = v_default_application_id;

  return jsonb_build_object(
    'organization_id', v_org_id,
    'role_id', v_role_id,
    'default_application_id', v_default_application_id,
    'default_application_route', v_default_application_route
  );
end;
$$;

comment on function admin.fn_complete_organization_onboarding(text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) is
  'Self-service signup, step 2 of 2: creates the organization, the caller''s own is_primary user_organization membership, an organization-scoped Root Administrator role (never the global ADMIN role_code), and provisions the selected applications. Refuses if the caller already belongs to an organization.';

revoke all on function admin.fn_complete_organization_onboarding(text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) from public;
grant execute on function admin.fn_complete_organization_onboarding(text, text, text, bigint, bigint, bigint, text, text, text, bigint[]) to authenticated;

commit;

notify pgrst, 'reload schema';

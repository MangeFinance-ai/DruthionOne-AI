-- Upgrades bootstrap so the first platform user is provisioned with FULL_ACCESS on every active
-- interface (not just whatever the ADMIN role's role_interface_privilege rows already happened
-- to contain), and wires future application_interface registrations to auto-provision the same
-- way. Existing records resolved dynamically, never hardcoded:
--   role.role_code = 'ADMIN' (role_name 'System Administrator')
--   privilege.privilege_code = 'FULL_ACCESS'
--   every application_interface where status = true
--
-- Idempotency:
--   role_interface_privilege has a real unique constraint (role_id, interface_id, privilege_id)
--   -- upserted via ON CONFLICT ... DO UPDATE, self-healing a stale DENY/inactive row rather
--   than just leaving it if one already exists under that key.
--   user_role has no such constraint (by design elsewhere in this schema -- see
--   fn_assign_access) -- same anti-join INSERT ... WHERE NOT EXISTS idiom reused here.

begin;

-- Return type is changing from bigint to jsonb -- CREATE OR REPLACE can't do that for the same
-- argument signature, so the old definition has to be dropped first.
drop function if exists admin.fn_bootstrap_register_administrator(uuid, text, bigint, text, text, bigint, bigint, bigint, text, text, text);

create or replace function admin.fn_bootstrap_register_administrator(
  p_auth_user_id uuid,
  p_email text,
  p_organization_id bigint,
  p_organization_code text,
  p_organization_name text,
  p_country_id bigint,
  p_state_id bigint,
  p_city_id bigint,
  p_first_name text,
  p_last_name text,
  p_display_name text
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_org_id bigint;
  v_user_id bigint;
  v_admin_role_id bigint;
  v_full_access_privilege_id bigint;
  v_active_interface_count int;
  v_grants_existing int;
  v_grants_added int;
  v_assignments_added int;
  v_assignments_existing int;
begin
  if p_auth_user_id is null or p_email is null then
    raise exception 'Missing authenticated identity.';
  end if;

  perform pg_advisory_xact_lock(hashtext('druthion_bootstrap'));

  if coalesce((select setup_completed from app_audit.installation_state limit 1), false) then
    raise exception 'Setup has already been completed.';
  end if;

  -- Resume support: a retried request with the SAME already-provisioned auth identity continues
  -- (re-running the idempotent steps below) instead of being rejected outright.
  select user_id into v_user_id from admin.app_user where auth_user_id = p_auth_user_id;

  -- Conflict detection: a different, unlinked app_user already claims this email -- refuse
  -- rather than silently overwriting or creating a duplicate profile.
  if v_user_id is null and exists (
    select 1 from admin.app_user where email = p_email and auth_user_id is distinct from p_auth_user_id
  ) then
    raise exception 'An app_user record for this email already exists and is not linked to this login. Resolve the conflict before retrying.';
  end if;

  if p_first_name is null or btrim(p_first_name) = '' or p_last_name is null or btrim(p_last_name) = '' or p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'First name, last name, and display name are required.';
  end if;

  select role_id into v_admin_role_id from admin.role where role_code = 'ADMIN' and status = true;
  if v_admin_role_id is null then
    raise exception 'The System Administrator role (role_code ADMIN) is not configured in this environment.';
  end if;

  select privilege_id into v_full_access_privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS' and status = true;
  if v_full_access_privilege_id is null then
    raise exception 'The FULL_ACCESS privilege is not configured in this environment.';
  end if;

  select count(*) into v_active_interface_count from admin.application_interface where status = true;
  if v_active_interface_count = 0 then
    raise exception 'No active application interfaces are registered -- cannot complete setup.';
  end if;

  if p_organization_id is not null then
    select organization_id into v_org_id from admin.organization where organization_id = p_organization_id and status = true;
    if v_org_id is null then
      raise exception 'The selected organization is not available.';
    end if;
  else
    if p_organization_code is null or btrim(p_organization_code) = '' or p_organization_name is null or btrim(p_organization_name) = '' then
      raise exception 'Organization code and name are required.';
    end if;
    insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, status)
    values (upper(btrim(p_organization_code)), btrim(p_organization_name), p_country_id, p_state_id, p_city_id, true)
    returning organization_id into v_org_id;
  end if;

  if v_user_id is null then
    insert into admin.app_user (organization_id, email, first_name, last_name, display_name, status, auth_user_id)
    values (v_org_id, p_email, btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), true, p_auth_user_id)
    returning user_id into v_user_id;
  else
    update admin.app_user
    set organization_id = v_org_id, email = p_email, first_name = btrim(p_first_name), last_name = btrim(p_last_name), display_name = btrim(p_display_name), status = true
    where user_id = v_user_id;
  end if;

  -- Ensure ADMIN has an active ALLOW/FULL_ACCESS grant on every active interface. xmax = 0
  -- distinguishes a freshly inserted row from one that already existed and was just corrected
  -- (e.g. a stale DENY) -- both land in the right end state, but the counts stay accurate.
  with upserted as (
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select v_admin_role_id, ai.interface_id, v_full_access_privilege_id, 'ALLOW', true
    from admin.application_interface ai
    where ai.status = true
    on conflict (role_id, interface_id, privilege_id) do update set effect = 'ALLOW', status = true
    returning (xmax = 0) as freshly_inserted
  )
  select count(*) filter (where freshly_inserted), count(*) filter (where not freshly_inserted)
  into v_grants_added, v_grants_existing
  from upserted;

  -- Ensure the bootstrap user holds the per-interface user_role assignment for every active
  -- interface, in the resolved organization.
  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_admin_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.application_interface ai
  where ai.status = true
    and not exists (
      select 1 from admin.user_role ur
      where ur.user_id = v_user_id and ur.role_id = v_admin_role_id and ur.interface_id = ai.interface_id and ur.status = true
    );
  get diagnostics v_assignments_added = row_count;
  v_assignments_existing := v_active_interface_count - v_assignments_added;

  -- Durable, attributed, timestamped bootstrap record -- this schema has no generic audit_log
  -- table; installation_state's completed_at/completed_by_user_id already serves that role.
  insert into app_audit.installation_state (singleton, setup_completed, completed_at, completed_by_user_id)
  values (true, true, now(), v_user_id)
  on conflict (singleton) do update set setup_completed = true, completed_at = now(), completed_by_user_id = v_user_id;

  return jsonb_build_object(
    'user_id', v_user_id,
    'organization_id', v_org_id,
    'admin_role_id', v_admin_role_id,
    'full_access_privilege_id', v_full_access_privilege_id,
    'active_interfaces', v_active_interface_count,
    'grants_existing', v_grants_existing,
    'grants_added', v_grants_added,
    'assignments_existing', v_assignments_existing,
    'assignments_added', v_assignments_added
  );
end;
$$;

revoke all on function admin.fn_bootstrap_register_administrator(uuid, text, bigint, text, text, bigint, bigint, bigint, text, text, text) from public, anon, authenticated;
grant execute on function admin.fn_bootstrap_register_administrator(uuid, text, bigint, text, text, bigint, bigint, bigint, text, text, text) to service_role;

-- Future interface registration: whenever an application_interface row becomes active (insert,
-- or an update that flips status to true), ADMIN automatically gets FULL_ACCESS on it, and every
-- (user, organization) pair currently holding ADMIN gets the matching user_role assignment.
-- Deliberately NOT calling the existing fn_sync_role_holders here -- that function requires a
-- live authenticated caller session and privilege check (by design, for its own UI action), and
-- this trigger must also fire safely from unattended contexts like a migration seeding a new
-- interface with no session at all.
create or replace function admin.fn_auto_provision_admin_for_interface()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_admin_role_id bigint;
  v_full_access_privilege_id bigint;
begin
  select role_id into v_admin_role_id from admin.role where role_code = 'ADMIN' and status = true;
  select privilege_id into v_full_access_privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS' and status = true;
  if v_admin_role_id is null or v_full_access_privilege_id is null then
    return new;
  end if;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  values (v_admin_role_id, new.interface_id, v_full_access_privilege_id, 'ALLOW', true)
  on conflict (role_id, interface_id, privilege_id) do update set effect = 'ALLOW', status = true;

  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select distinct ur.user_id, v_admin_role_id, ur.organization_id, new.application_id, new.module_id, new.interface_id, true
  from admin.user_role ur
  where ur.role_id = v_admin_role_id and ur.status = true
    and not exists (
      select 1 from admin.user_role ur2
      where ur2.user_id = ur.user_id and ur2.role_id = v_admin_role_id
        and ur2.organization_id = ur.organization_id and ur2.interface_id = new.interface_id and ur2.status = true
    );

  return new;
end;
$$;

drop trigger if exists trg_auto_provision_admin_for_interface on admin.application_interface;
create trigger trg_auto_provision_admin_for_interface
  after insert or update of status on admin.application_interface
  for each row
  when (new.status = true)
  execute function admin.fn_auto_provision_admin_for_interface();

commit;

-- Revises the bootstrap flow: existing-vs-new organization choice, and moves real
-- authorization onto an installer-controlled setup token instead of "no admin exists yet"
-- (that boolean is now only used to pick which screen the frontend shows -- it is not treated
-- as authorization for the sensitive operations below).
--
-- fn_bootstrap_register_administrator is now callable ONLY by service_role: the new
-- bootstrap-administrator Edge Function is the sole caller, gated by a BOOTSTRAP_SETUP_TOKEN
-- secret it checks before ever touching the database. No authenticated or anon role can invoke
-- it directly. Organization/app_user data stays ungranted to anon (no policy added here) --
-- listing organizations for the picker happens via the Edge Function's service-role client, not
-- a table policy.

begin;

-- Durable, decoupled from "does an ADMIN user_role row currently exist" -- deleting every admin
-- later (e.g. a test reset) does not flip this back to false on its own; only an explicit,
-- operator-run UPDATE against this table reopens bootstrap.
create table if not exists app_audit.installation_state (
  singleton boolean primary key default true,
  constraint installation_state_singleton check (singleton),
  setup_completed boolean not null default false,
  completed_at timestamptz,
  completed_by_user_id bigint references admin.app_user (user_id)
);
insert into app_audit.installation_state (singleton) values (true) on conflict (singleton) do nothing;

alter table app_audit.installation_state enable row level security;
-- No policies granted to anon/authenticated: the only reader is fn_platform_initialized()
-- (security definer, below), and the only writer is fn_bootstrap_register_administrator()
-- (security definer, below) plus service_role directly (for an operator-run reopen).

create or replace function admin.fn_platform_initialized()
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select coalesce((select setup_completed from app_audit.installation_state limit 1), false);
$$;

grant execute on function admin.fn_platform_initialized() to anon, authenticated;

drop function if exists admin.fn_bootstrap_register_administrator(text, text, bigint, bigint, bigint, text, text, text);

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
returns bigint
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_org_id bigint;
  v_user_id bigint;
  v_admin_role_id bigint;
  v_admin_grant_count int;
begin
  if p_auth_user_id is null or p_email is null then
    raise exception 'Missing authenticated identity.';
  end if;

  -- Serializes concurrent bootstrap attempts the same way as before: the second caller blocks
  -- here until the first caller's transaction commits or rolls back.
  perform pg_advisory_xact_lock(hashtext('druthion_bootstrap'));

  if coalesce((select setup_completed from app_audit.installation_state limit 1), false) then
    raise exception 'Setup has already been completed.';
  end if;

  if exists (select 1 from admin.app_user where auth_user_id = p_auth_user_id) then
    raise exception 'This account has already been provisioned.';
  end if;

  if p_first_name is null or btrim(p_first_name) = '' or p_last_name is null or btrim(p_last_name) = '' or p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'First name, last name, and display name are required.';
  end if;

  select role_id into v_admin_role_id from admin.role where role_code = 'ADMIN' and status = true;
  if v_admin_role_id is null then
    raise exception 'The ADMIN role is not configured in this environment.';
  end if;

  -- Refuses to complete setup with an administrator who would end up with zero grants --
  -- reports the missing configuration instead of a silently unusable account.
  select count(*) into v_admin_grant_count
  from admin.role_interface_privilege
  where role_id = v_admin_role_id and status = true and effect = 'ALLOW';
  if v_admin_grant_count = 0 then
    raise exception 'The ADMIN role has no active application grants configured. Configure its Application Grants before completing setup.';
  end if;

  if p_organization_id is not null then
    -- Use Existing Organization: reused as-is, never modified, never duplicated.
    select organization_id into v_org_id from admin.organization where organization_id = p_organization_id and status = true;
    if v_org_id is null then
      raise exception 'The selected organization is not available.';
    end if;
  else
    -- Create New Organization: exactly one new row.
    if p_organization_code is null or btrim(p_organization_code) = '' or p_organization_name is null or btrim(p_organization_name) = '' then
      raise exception 'Organization code and name are required.';
    end if;
    insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, status)
    values (upper(btrim(p_organization_code)), btrim(p_organization_name), p_country_id, p_state_id, p_city_id, true)
    returning organization_id into v_org_id;
  end if;

  insert into admin.app_user (organization_id, email, first_name, last_name, display_name, status, auth_user_id)
  values (v_org_id, p_email, btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), true, p_auth_user_id)
  returning user_id into v_user_id;

  -- Same insert shape fn_assign_access uses for every other role assignment -- grants exactly
  -- what ADMIN's own Application Grants currently define, nothing wider.
  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_admin_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.application_interface ai
  where ai.status = true
    and ai.interface_id in (
      select interface_id from admin.role_interface_privilege
      where role_id = v_admin_role_id and status = true and effect = 'ALLOW'
    );

  update app_audit.installation_state
  set setup_completed = true, completed_at = now(), completed_by_user_id = v_user_id;

  return v_user_id;
end;
$$;

revoke all on function admin.fn_bootstrap_register_administrator(uuid, text, bigint, text, text, bigint, bigint, bigint, text, text, text) from public, anon, authenticated;
grant execute on function admin.fn_bootstrap_register_administrator(uuid, text, bigint, text, text, bigint, bigint, bigint, text, text, text) to service_role;

commit;

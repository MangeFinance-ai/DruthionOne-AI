-- First-run bootstrap: lets the very first visitor create an organization and register
-- themselves as the platform's first System Administrator, entirely through Supabase Auth
-- (this is the pragmatic bridge approved for now -- not the hardened custom-auth backend
-- described separately; see conversation history for that larger, not-yet-started scope).
--
-- Two functions:
--   fn_platform_initialized()             -- anon+authenticated readable, tells the frontend
--                                             whether to show the bootstrap wizard or the normal
--                                             sign-in screen. Reveals nothing but a boolean.
--   fn_bootstrap_register_administrator() -- authenticated only. Called right after the client's
--                                             own supabase.auth.signUp() succeeds. Re-checks
--                                             "no admin exists yet" INSIDE the transaction, under
--                                             an advisory lock, so two concurrent signups can't
--                                             both win -- the loser's transaction sees the
--                                             winner's row and is rejected before writing
--                                             anything. Creates the organization, the app_user
--                                             profile (linked to the caller's own auth.uid()),
--                                             and grants them everything the ADMIN role currently
--                                             defines (mirrors fn_assign_access's own insert
--                                             pattern -- never a separate, wider grant).

create or replace function admin.fn_platform_initialized()
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (
    select 1 from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id
    where r.role_code = 'ADMIN' and ur.status = true
  );
$$;

grant execute on function admin.fn_platform_initialized() to anon, authenticated;

create or replace function admin.fn_bootstrap_register_administrator(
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
  v_auth_user_id uuid := auth.uid();
  v_email text;
  v_org_id bigint;
  v_user_id bigint;
  v_admin_role_id bigint;
begin
  if v_auth_user_id is null then
    raise exception 'Not authenticated.';
  end if;

  -- Serializes concurrent bootstrap attempts: the second caller blocks here until the first
  -- caller's transaction commits or rolls back, then re-evaluates the "already initialized"
  -- check below with up-to-date data -- so two simultaneous requests can never both pass it.
  perform pg_advisory_xact_lock(hashtext('druthion_bootstrap'));

  if exists (
    select 1 from admin.user_role ur
    join admin.role r on r.role_id = ur.role_id
    where r.role_code = 'ADMIN' and ur.status = true
  ) then
    raise exception 'Setup has already been completed.';
  end if;

  if exists (select 1 from admin.app_user where auth_user_id = v_auth_user_id) then
    raise exception 'This account has already been provisioned.';
  end if;

  if p_organization_code is null or btrim(p_organization_code) = '' or p_organization_name is null or btrim(p_organization_name) = '' then
    raise exception 'Organization code and name are required.';
  end if;
  if p_first_name is null or btrim(p_first_name) = '' or p_last_name is null or btrim(p_last_name) = '' or p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'First name, last name, and display name are required.';
  end if;

  select email into v_email from auth.users where id = v_auth_user_id;

  select role_id into v_admin_role_id from admin.role where role_code = 'ADMIN' and status = true;
  if v_admin_role_id is null then
    raise exception 'The ADMIN role is not configured in this environment.';
  end if;

  insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, status)
  values (upper(btrim(p_organization_code)), btrim(p_organization_name), p_country_id, p_state_id, p_city_id, true)
  returning organization_id into v_org_id;

  insert into admin.app_user (organization_id, email, first_name, last_name, display_name, status, auth_user_id)
  values (v_org_id, v_email, btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), true, v_auth_user_id)
  returning user_id into v_user_id;

  -- Grants exactly what the ADMIN role's own Application Grants currently define, in the new
  -- organization -- the same insert shape fn_assign_access uses for every other role assignment.
  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_admin_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.application_interface ai
  where ai.status = true
    and ai.interface_id in (
      select interface_id from admin.role_interface_privilege
      where role_id = v_admin_role_id and status = true and effect = 'ALLOW'
    );

  return v_user_id;
end;
$$;

revoke all on function admin.fn_bootstrap_register_administrator(text, text, bigint, bigint, bigint, text, text, text) from public;
grant execute on function admin.fn_bootstrap_register_administrator(text, text, bigint, bigint, bigint, text, text, text) to authenticated;

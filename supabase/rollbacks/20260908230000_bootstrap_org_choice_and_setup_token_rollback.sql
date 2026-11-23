-- Rollback for supabase/migrations/20260908230000_bootstrap_org_choice_and_setup_token.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.
--
-- Restores the previous (still working, previously-deployed) bootstrap function signature that
-- derived the caller from auth.uid() and had no organization-choice or setup-token gating.

begin;

drop function if exists admin.fn_bootstrap_register_administrator(uuid, text, bigint, text, text, bigint, bigint, bigint, text, text, text);
drop table if exists app_audit.installation_state;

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

  select email into v_email from auth.users where id = v_auth_user_id;
  select role_id into v_admin_role_id from admin.role where role_code = 'ADMIN' and status = true;

  insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, status)
  values (upper(btrim(p_organization_code)), btrim(p_organization_name), p_country_id, p_state_id, p_city_id, true)
  returning organization_id into v_org_id;

  insert into admin.app_user (organization_id, email, first_name, last_name, display_name, status, auth_user_id)
  values (v_org_id, v_email, btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), true, v_auth_user_id)
  returning user_id into v_user_id;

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

commit;

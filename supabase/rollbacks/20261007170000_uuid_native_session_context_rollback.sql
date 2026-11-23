-- Rollback for 20261007170000_uuid_native_session_context.sql: restores the exact prior bodies and drops the uuid overloads.
begin;
CREATE OR REPLACE FUNCTION admin.fn_switch_organization(p_organization_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
  v_is_member boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  -- 280000: a session that must still change its temporary password may not change its active organization or application.
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_has_any_access := exists (select 1 from admin.user_organization where auth_user_id = auth.uid() and status = true)
    or exists (select 1 from admin.user_role where auth_user_id = auth.uid() and status = true);
  if not v_has_any_access then
    raise exception 'No active access was found for the current session.';
  end if;
  v_user_id := admin.fn_legacy_user_id_for(auth.uid());
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then
    raise exception 'Organization % is unknown.', p_organization_id;
  end if;
  if not admin.fn_is_organization_effectively_active(p_organization_id) then
    raise exception 'Your organization is inactive. Contact your organization administrator or platform support.';
  end if;

  if admin.fn_is_confirmed_administrator() then
    null;
  else
    select exists (
      select 1 from admin.user_organization
      where auth_user_id = auth.uid() and organization_id = p_organization_id and status = true
    ) into v_is_member;

    if not v_is_member then
      raise exception 'You are not a member of this organization.';
    end if;
  end if;

  -- ⚠️ Phase 1.1, D3: the ONLY place this function needs a legacy id. admin.user_context.user_id is that
  --    table's primary key and NOT NULL, and it is dual-written. Every authorization check above has
  --    already passed, so this is a data-shape requirement, not an authorization answer.
  if v_user_id is null then
    raise exception 'No legacy identity mapping (admin.app_user) exists for this login, and admin.user_context.user_id still requires one. Link this Auth account to an app user.';
  end if;

  insert into admin.user_context (user_id, auth_user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, auth.uid(), p_organization_id, null, now())
  on conflict (auth_user_id) do update
  set active_organization_id = excluded.active_organization_id,
      active_application_id = null,
      updated_at = now();
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_switch_application(p_application_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  -- 280000: a session that must still change its temporary password may not change its active organization or application.
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_has_any_access := exists (select 1 from admin.user_organization where auth_user_id = auth.uid() and status = true)
    or exists (select 1 from admin.user_role where auth_user_id = auth.uid() and status = true);
  if not v_has_any_access then
    raise exception 'No active access was found for the current session.';
  end if;
  v_user_id := admin.fn_legacy_user_id_for(auth.uid());
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where auth_user_id = auth.uid();
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  if not admin.fn_is_organization_effectively_active(v_active_org_id) then
    raise exception 'Your organization is inactive. Contact your organization administrator or platform support.';
  end if;

  if not admin.fn_effective_organization_application(
    v_active_org_id,
    p_application_id
  ) then
    raise exception 'Application % is not available to the active organization.', p_application_id;
  end if;

  select exists (
    select 1
    from admin.user_role ur
    join admin.organization_role orole
      on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
    join admin.role_application ra
      on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
    where ur.auth_user_id = auth.uid() and ur.organization_id = v_active_org_id and ur.status = true
  ) into v_authorized;

  if admin.fn_is_confirmed_administrator() then
    v_authorized :=
      v_authorized
      or admin.fn_is_confirmed_administrator_in_org(v_active_org_id);

    if not v_authorized then
      raise exception 'Platform administrators use an application explicitly granted to them, or provisioned to the active organization.';
    end if;
  else
    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  -- ⚠️ Phase 1.1, D3: the ONLY place this function needs a legacy id. admin.user_context.user_id is that
  --    table's primary key and NOT NULL, and it is dual-written. Every authorization check above has
  --    already passed, so this is a data-shape requirement, not an authorization answer.
  if v_user_id is null then
    raise exception 'No legacy identity mapping (admin.app_user) exists for this login, and admin.user_context.user_id still requires one. Link this Auth account to an app user.';
  end if;

  insert into admin.user_context (user_id, auth_user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, auth.uid(), v_active_org_id, p_application_id, now())
  on conflict (auth_user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_record_login_event(p_session_id text, p_organization_id bigint, p_application_id bigint)
 RETURNS app_audit.user_login_session
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_headers json;
  v_row app_audit.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;

  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;

  insert into app_audit.user_login_session (
    app_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    v_caller_user_id, p_organization_id, p_application_id, p_session_id, now(), now(),
    nullif(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1), ''),
    nullif(v_headers->>'user-agent', ''), 'LOGIN'
  )
  on conflict (session_id) do update
  set organization_id = excluded.organization_id, application_id = excluded.application_id,
      last_activity_at = now()
  returning * into v_row;

  return v_row;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_record_activity_ping(p_session_id text, p_organization_id bigint, p_application_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update app_audit.user_login_session
  set last_activity_at = now(),
      organization_id = coalesce(p_organization_id, organization_id),
      application_id = coalesce(p_application_id, application_id),
      event_type = case when p_organization_id is distinct from organization_id then 'SWITCH_ORGANIZATION'
                        when p_application_id is distinct from application_id then 'SWITCH_APPLICATION'
                        else 'ACTIVITY' end
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_record_logout_event(p_session_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update app_audit.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_update_own_profile(p_first_name text, p_last_name text, p_display_name text, p_profile_image_path text, p_profile_image_updated_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  if p_display_name is null or length(btrim(p_display_name)) = 0 then
    raise exception 'Display name is required.';
  end if;

  update admin.app_user
  set first_name = p_first_name,
      last_name = p_last_name,
      display_name = p_display_name,
      profile_image_path = p_profile_image_path,
      profile_image_updated_at = p_profile_image_updated_at,
      updated_at = now()
  where auth_user_id = auth.uid();

  if not found then
    raise exception 'No active app user found for the current session.';
  end if;
end;
$function$;

drop function if exists admin.fn_may_impersonate_in_org(uuid, bigint);

drop function if exists admin.fn_impersonation_scope(uuid, uuid, bigint);

drop function if exists admin.fn_start_impersonation_session(uuid, bigint, text);

CREATE OR REPLACE FUNCTION admin.fn_end_impersonation_session(p_session_id uuid, p_outcome text DEFAULT 'ENDED'::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_initiator_id bigint;
begin
  if p_outcome not in ('ENDED', 'REVOKED', 'EXPIRED', 'ERROR') then
    raise exception 'Invalid outcome value: %', p_outcome;
  end if;

  select user_id into v_initiator_id
  from admin.app_user
  where auth_user_id = auth.uid();

  update app_audit.impersonation_audit
     set end_time = now(), outcome = p_outcome
   where session_id = p_session_id
     and initiator_user_id = v_initiator_id
     and end_time is null;

  if not found then
    raise exception 'No active impersonation session found for this session id and user.';
  end if;
end;
$function$;

drop function if exists admin.fn_provisioning_diagnostics(uuid, bigint);
commit;
notify pgrst, 'reload schema';

-- Druthion One -- STAGE 4e of the admin.app_user decommissioning: context, session audit, own profile, impersonation and diagnostics on Auth UUIDs. (docs/APP-USER-DECOMMISSION-PLAN.md)
--   Rewritten in place: fn_switch_organization, fn_switch_application (write user_context by auth_user_id only), fn_record_login_event / fn_record_activity_ping /
--   fn_record_logout_event (app_audit.user_login_session.auth_user_id), fn_update_own_profile (now edits the caller's OWN wfo.wfo_employee record in the ACTIVE
--   organization -- there is no second profile), fn_end_impersonation_session.
--   New UUID overloads: fn_may_impersonate_in_org(uuid, bigint), fn_impersonation_scope(uuid, uuid, bigint), fn_start_impersonation_session(uuid, bigint, text),
--   fn_provisioning_diagnostics(uuid, bigint) (read-only; also warns when a held role has no active interface grants).
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_remove_access(uuid,bigint,bigint)') is null then raise exception '20261007170000 requires migration 20261007140000. Nothing was changed.'; end if;
end $pre$;

CREATE OR REPLACE FUNCTION admin.fn_switch_organization(p_organization_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_is_member boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_has_any_access := exists (select 1 from admin.user_organization where auth_user_id = auth.uid() and status = true)
    or exists (select 1 from admin.user_role where auth_user_id = auth.uid() and status = true);
  if not v_has_any_access then
    raise exception 'No active access was found for the current session.';
  end if;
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
  insert into admin.user_context (auth_user_id, active_organization_id, active_application_id, updated_at)
  values (auth.uid(), p_organization_id, null, now())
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
  v_active_org_id bigint;
  v_authorized boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_has_any_access := exists (select 1 from admin.user_organization where auth_user_id = auth.uid() and status = true)
    or exists (select 1 from admin.user_role where auth_user_id = auth.uid() and status = true);
  if not v_has_any_access then
    raise exception 'No active access was found for the current session.';
  end if;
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
  insert into admin.user_context (auth_user_id, active_organization_id, active_application_id, updated_at)
  values (auth.uid(), v_active_org_id, p_application_id, now())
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
  v_headers json;
  v_row app_audit.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if not admin.fn_auth_account_usable(auth.uid()) then raise exception 'No active account was found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;
  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;
  insert into app_audit.user_login_session (
    auth_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    auth.uid(), p_organization_id, p_application_id, p_session_id, now(), now(),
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
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if not admin.fn_auth_account_usable(auth.uid()) then raise exception 'No active account was found for the caller.'; end if;
  update app_audit.user_login_session
  set last_activity_at = now(),
      organization_id = coalesce(p_organization_id, organization_id),
      application_id = coalesce(p_application_id, application_id),
      event_type = case when p_organization_id is distinct from organization_id then 'SWITCH_ORGANIZATION'
                        when p_application_id is distinct from application_id then 'SWITCH_APPLICATION'
                        else 'ACTIVITY' end
  where session_id = p_session_id and auth_user_id = auth.uid() and logout_at is null;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_record_logout_event(p_session_id text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if not admin.fn_auth_account_usable(auth.uid()) then raise exception 'No active account was found for the caller.'; end if;
  update app_audit.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and auth_user_id = auth.uid() and logout_at is null;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_update_own_profile(p_first_name text, p_last_name text, p_display_name text, p_profile_image_path text, p_profile_image_updated_at timestamp with time zone)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if p_display_name is null or length(btrim(p_display_name)) = 0 then
    raise exception 'Display name is required.';
  end if;
  -- The canonical profile is the caller's OWN employee record in the ACTIVE organization (wfo.wfo_employee, keyed by auth_user_id). The display name is stored as
  -- the preferred name when it differs from "first last". Employment fields, number, status and login identity are not reachable from here.
  update wfo.wfo_employee e
     set first_name = coalesce(nullif(btrim(p_first_name), ''), e.first_name),
         last_name = coalesce(nullif(btrim(p_last_name), ''), e.last_name),
         preferred_name = case when btrim(p_display_name) = btrim(coalesce(nullif(btrim(p_first_name), ''), e.first_name) || ' ' || coalesce(nullif(btrim(p_last_name), ''), e.last_name)) then null else btrim(p_display_name) end,
         profile_image_path = p_profile_image_path,
         profile_image_updated_at = p_profile_image_updated_at
   where e.auth_user_id = auth.uid() and e.organization_id = v_org;
  if not found then
    raise exception 'No employee record was found for you in the active organization; a platform administrator without one has no workforce profile to edit.' using errcode = 'P0002';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_may_impersonate_in_org(p_auth_user_id uuid, p_organization_id bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_org_admin_role bigint;
begin
  if p_auth_user_id is null or p_organization_id is null or auth.uid() is null then
    return false;
  end if;
  if admin.fn_user_holds_admin_role(auth.uid()) then
    return exists (
      select 1 from admin.organization
      where organization_id = p_organization_id and status = true
    );
  end if;
  select role_id into v_org_admin_role
  from admin.role
  where role_code = 'ORG_ADMIN' and organization_id is null and status = true;
  if v_org_admin_role is null then
    return false;
  end if;
  return exists (
    select 1
    from admin.fn_authorized_organizations() ao
    join admin.user_role ur
      on ur.auth_user_id = auth.uid()
     and ur.role_id = v_org_admin_role
     and ur.organization_id = ao.anchor_organization_id
     and ur.status = true
    where ao.organization_id = p_organization_id
      and ao.status = true
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_impersonation_scope(p_admin_auth_user_id uuid, p_target_auth_user_id uuid, p_organization_id bigint)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select coalesce(
    jsonb_agg(jsonb_build_object('interface_id', a.interface_id, 'privilege_id', a.privilege_id)),
    '[]'::jsonb
  )
  from admin.fn_effective_interface_privileges(p_admin_auth_user_id, p_organization_id) a
  join admin.fn_effective_interface_privileges(p_target_auth_user_id, p_organization_id) t
    on t.interface_id = a.interface_id and t.privilege_id = a.privilege_id;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_start_impersonation_session(p_target_auth_user_id uuid, p_organization_id bigint, p_reason text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_initiator_id uuid := auth.uid();
  v_has_impersonation_grant boolean;
  v_target_in_org boolean;
  v_scope jsonb;
  v_session_id uuid;
begin
  if p_target_auth_user_id is null or p_organization_id is null then
    raise exception 'Target user and organization are required.';
  end if;
  if p_reason is null or length(btrim(p_reason)) = 0 then
    raise exception 'A reason is required to start an impersonation session.';
  end if;
  if auth.uid() is null or not admin.fn_auth_account_usable(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  if v_initiator_id = p_target_auth_user_id then
    raise exception 'You cannot impersonate yourself.';
  end if;
  select exists (
    select 1
    from admin.fn_effective_interface_privileges(v_initiator_id, p_organization_id) fp
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ai.interface_code = 'IMPERSONATION'
  ) into v_has_impersonation_grant;
  if not v_has_impersonation_grant then
    raise exception 'You do not have permission to impersonate users in this organization.';
  end if;
  if not admin.fn_may_impersonate_in_org(v_initiator_id, p_organization_id) then
    raise exception 'Only Platform Root, or an Organization Admin acting within their own organization''s subtree, may impersonate users.';
  end if;
  select exists (
    select 1 from admin.user_role ur
    where ur.auth_user_id = p_target_auth_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ) into v_target_in_org;
  if not v_target_in_org then
    raise exception 'Target user does not belong to the specified organization.';
  end if;
  v_scope := admin.fn_impersonation_scope(v_initiator_id, p_target_auth_user_id, p_organization_id);
  v_session_id := gen_random_uuid();
  insert into app_audit.impersonation_audit
    (session_id, initiator_auth_user_id, target_auth_user_id, organization_id, reason, effective_scope, start_time, outcome)
  values
    (v_session_id, v_initiator_id, p_target_auth_user_id, p_organization_id, p_reason, v_scope, now(), 'STARTED');
  return v_session_id;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_end_impersonation_session(p_session_id uuid, p_outcome text DEFAULT 'ENDED'::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_initiator_id uuid := auth.uid();
begin
  if p_outcome not in ('ENDED', 'REVOKED', 'EXPIRED', 'ERROR') then
    raise exception 'Invalid outcome value: %', p_outcome;
  end if;
  update app_audit.impersonation_audit
     set end_time = now(), outcome = p_outcome
   where session_id = p_session_id
     and initiator_auth_user_id = v_initiator_id
     and end_time is null;
  if not found then
    raise exception 'No active impersonation session found for this session id and user.';
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_provisioning_diagnostics(p_auth_user_id uuid, p_organization_id bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'wfo', 'auth', 'pg_temp'
AS $function$
declare
  v_org_id bigint;
  v_org admin.organization%rowtype;
  v_login text;
  v_employee jsonb;
  v_org_roles jsonb;
  v_app_roles jsonb;
  v_provisioned jsonb;
  v_warnings text[] := '{}';
  v_is_org_admin boolean;
  v_missing_admin_apps text[];
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may view provisioning diagnostics.';
  end if;
  select u.email into v_login from auth.users u where u.id = p_auth_user_id and u.deleted_at is null;
  if v_login is null then
    raise exception 'Login % was not found.', p_auth_user_id;
  end if;
  v_org_id := coalesce(p_organization_id,
    (select uo.organization_id from admin.user_organization uo where uo.auth_user_id = p_auth_user_id and uo.status order by uo.is_primary desc, uo.created_at limit 1));
  select * into v_org from admin.organization where organization_id = v_org_id;
  if v_org_id is null then
    v_warnings := array_append(v_warnings, 'This login has no active organization membership.');
  end if;
  select jsonb_build_object('employee_id', e.employee_id, 'employee_number', e.employee_number, 'employment_status', e.employment_status,
                            'display_name', coalesce(nullif(btrim(e.preferred_name), ''), btrim(e.first_name || ' ' || e.last_name)))
    into v_employee
  from wfo.wfo_employee e where e.auth_user_id = p_auth_user_id and e.organization_id = v_org_id limit 1;
  if v_employee is null and not admin.fn_global_admin_principal(p_auth_user_id) then
    v_warnings := array_append(v_warnings, 'This login has no employee record in the organization -- it cannot access it (a global System Administrator is the only exception).');
  end if;
  select jsonb_agg(jsonb_build_object('role_id', r.role_id, 'role_code', r.role_code, 'role_name', r.role_name))
    into v_org_roles
  from (select distinct ur.role_id from admin.user_role ur where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org_id and ur.status = true) x
  join admin.role r on r.role_id = x.role_id
  where r.application_id = (select application_id from admin.application where application_code = 'ROOT');
  select jsonb_agg(jsonb_build_object('application_id', a.application_id, 'application_code', a.application_code, 'role_id', r.role_id, 'role_code', r.role_code))
    into v_app_roles
  from (select distinct ur.role_id from admin.user_role ur where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org_id and ur.status = true) x
  join admin.role r on r.role_id = x.role_id
  join admin.application a on a.application_id = r.application_id and a.application_code <> 'ROOT';
  select jsonb_agg(jsonb_build_object('application_id', a.application_id, 'application_code', a.application_code, 'application_name', a.application_name, 'status', oa.status))
    into v_provisioned
  from admin.organization_application oa join admin.application a on a.application_id = oa.application_id
  where oa.organization_id = v_org_id;
  v_is_org_admin := exists (
    select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
    where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org_id and ur.status = true);
  if v_is_org_admin then
    select array_agg(a.application_name) into v_missing_admin_apps
    from admin.organization_application oa
    join admin.application a on a.application_id = oa.application_id
    where oa.organization_id = v_org_id and oa.status = true and a.default_admin_role_code is not null
      and not exists (
        select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = a.default_admin_role_code and r.organization_id is null
        where ur.auth_user_id = p_auth_user_id and ur.organization_id = v_org_id and ur.status = true);
    if v_missing_admin_apps is not null and array_length(v_missing_admin_apps, 1) > 0 then
      v_warnings := array_append(v_warnings, 'Organization Admin, but missing the automatic application administrator role for: ' || array_to_string(v_missing_admin_apps, ', ') || '.');
    end if;
  end if;
  if exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = p_auth_user_id and ur.status
             and not exists (select 1 from admin.role_interface_privilege p where p.role_id = r.role_id and p.status and p.effect = 'ALLOW')) then
    v_warnings := array_append(v_warnings, 'A role held by this login has no active interface grants.');
  end if;
  return jsonb_build_object(
    'auth_user_id', p_auth_user_id,
    'login_email', v_login,
    'organization_id', v_org_id,
    'organization_name', v_org.organization_name,
    'is_system_administrator', admin.fn_global_admin_principal(p_auth_user_id),
    'employee', v_employee,
    'organization_roles', coalesce(v_org_roles, '[]'::jsonb),
    'application_roles', coalesce(v_app_roles, '[]'::jsonb),
    'provisioned_applications', coalesce(v_provisioned, '[]'::jsonb),
    'warnings', to_jsonb(v_warnings)
  );
end;
$function$;

do $post$
declare v_bad text;
begin
  select string_agg(x.sig, ', ') into v_bad from (values
    ('admin.fn_switch_organization(bigint)'), ('admin.fn_switch_application(bigint)'), ('admin.fn_record_login_event(text,bigint,bigint)'), ('admin.fn_record_activity_ping(text,bigint,bigint)'),
    ('admin.fn_record_logout_event(text)'), ('admin.fn_update_own_profile(text,text,text,text,timestamp with time zone)'), ('admin.fn_end_impersonation_session(uuid,text)'),
    ('admin.fn_may_impersonate_in_org(uuid,bigint)'), ('admin.fn_impersonation_scope(uuid,uuid,bigint)'), ('admin.fn_start_impersonation_session(uuid,bigint,text)'),
    ('admin.fn_provisioning_diagnostics(uuid,bigint)')) x(sig)
  where (select p.prosrc from pg_proc p where p.oid = x.sig::regprocedure) ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id';
  if v_bad is not null then raise exception '20261007170000 post-condition failed: still referencing the legacy identity: %', v_bad; end if;
end $post$;
revoke all on function admin.fn_may_impersonate_in_org(uuid, bigint), admin.fn_impersonation_scope(uuid, uuid, bigint) from public, anon, authenticated;
revoke all on function admin.fn_start_impersonation_session(uuid, bigint, text), admin.fn_provisioning_diagnostics(uuid, bigint) from public, anon;
grant execute on function admin.fn_start_impersonation_session(uuid, bigint, text), admin.fn_provisioning_diagnostics(uuid, bigint) to authenticated;
commit;
notify pgrst, 'reload schema';

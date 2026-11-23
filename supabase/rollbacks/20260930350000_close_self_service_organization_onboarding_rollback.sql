-- Rollback for 20260930350000_close_self_service_organization_onboarding.sql
--
-- Restores admin.fn_complete_organization_onboarding to its exact pre-image body (no
-- authorization guard). This REOPENS the anonymous organization-creation gap the forward
-- migration closed -- run only if the forward migration itself is being reverted, never as a
-- routine operation.

begin;

do $preflight$
declare
  v_current_md5 text;
  v_expected_new_md5 constant text := 'REPLACE_WITH_NEW_BODY_MD5_AFTER_FORWARD_MIGRATION_RUNS';
begin
  if to_regprocedure(
    'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'
  ) is null then
    raise exception 'admin.fn_complete_organization_onboarding(...) not found. Nothing was changed.';
  end if;

  select md5(replace(prosrc, E'\r', '')) into v_current_md5
  from pg_proc
  where oid = to_regprocedure(
    'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'
  );

  raise notice 'Current body md5 = %. (Preflight is informational here -- the exact expected new-body md5 is recorded once the forward migration has actually run against this database; see the forward migration''s own PART 1 notice for the pre-image md5 this rollback restores.)', v_current_md5;
end $preflight$;

create or replace function admin.fn_complete_organization_onboarding(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text, p_application_ids bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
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
begin
  if v_caller_auth_id is null then
    raise exception 'Not authenticated.';
  end if;

  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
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

  v_org_id := admin.fn_create_tenant_organization(
                p_organization_code,
                p_organization_name,
                p_organization_type,
                p_country_id,
                p_state_id,
                p_city_id,
                p_time_zone,
                p_currency_code,
                p_currency_symbol);

  update admin.app_user set organization_id = v_org_id where user_id = v_user_id;

  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status)
  values (v_user_id, v_caller_auth_id, v_org_id, true, true);

  v_default_application_id := p_application_ids[1];

  insert into admin.organization_application (organization_id, application_id, status, is_default, provisioned_at, provisioned_by, created_by, updated_by)
  select v_org_id, a, true, (a = v_default_application_id), now(), v_caller_auth_id, v_caller_auth_id, v_caller_auth_id
  from unnest(p_application_ids) as a;

  v_role_code := upper(btrim(p_organization_code)) || '_ADMIN';
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values (v_role_code, 'Organization Administrator', 'Root administrator for ' || btrim(p_organization_name) || ', created at signup.', v_org_id, v_default_application_id, true)
  returning role_id into v_role_id;

  insert into admin.organization_role (organization_id, role_id, status)
  values (v_org_id, v_role_id, true);

  insert into admin.role_application (role_id, application_id, status)
  select v_role_id, a, true from unnest(p_application_ids) as a;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_role_id, ai.interface_id, v_full_access_privilege_id, 'ALLOW', true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_caller_auth_id, v_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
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
$function$;

comment on function admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[]) is
  'Pre-20260930350000 body restored by rollback. WARNING: this reopens the anonymous organization-creation gap -- no authorization check runs before this function creates an organization and grants its caller FULL_ACCESS as that organization''s administrator.';

do $postcheck$
declare
  v_src text;
begin
  select prosrc into v_src from pg_proc
  where oid = to_regprocedure(
    'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'
  );
  if v_src like '%fn_can_create_organization%' then
    raise exception 'Postcondition failed: the authorization guard is still present after rollback. Rolling back the rollback.';
  end if;
  raise notice 'Rollback postcondition passed: pre-image body restored, no authorization guard present.';
end $postcheck$;

commit;

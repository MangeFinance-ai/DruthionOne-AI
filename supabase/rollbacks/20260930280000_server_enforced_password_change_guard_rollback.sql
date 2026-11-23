-- Rollback for 20260930280000_server_enforced_password_change_guard.sql.
--
-- WHAT THIS REVERSES: everything that migration introduces --
--   * deactivates the pre-request hook (only if it is still OURS -- another function configured since is left alone, with a warning);
--   * drops every must_change_password_guard policy (admin, wfo, mfin, storage.objects);
--   * restores admin.fn_effective_interface_privileges, admin.fn_caller_organization_id, admin.fn_switch_organization and
--     admin.fn_switch_application to their 20260930230000 bodies (md5-guarded);
--   * restores admin.fn_update_own_profile, admin.fn_set_organization_status, admin.fn_save_organization_application,
--     admin.fn_onboard_organization and admin.fn_complete_organization_onboarding (PART C2 of the migration) to their pre-audit bodies,
--     i.e. without the must_change_password guard call (md5-guarded);
--   * drops admin.fn_pre_request_guard() and admin.fn_session_must_change_password().
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. AFTER THIS ROLLBACK A USER WHO STILL HOLDS A TEMPORARY PASSWORD IS NOT STOPPED BY THE DATABASE: only the browser's route guard
--       remains, exactly as before 280000. Do not roll this back while any account is flagged unless that is understood.
--   L2. ORDER: roll back 300000 and 290000 FIRST (they call these functions). The Edge Functions' own guard (_shared/session-guard.ts) is
--       code, not database state, and is unaffected.
--
-- Safe to run when the migration was never applied: the guards accept either body, every DROP is IF EXISTS.

begin;

do $$
declare
  v_eff text; v_org text; v_swo text; v_swa text; v_cfg text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_swo from pg_proc p where p.oid = to_regprocedure('admin.fn_switch_organization(bigint)');
  select md5(replace(p.prosrc, E'\r', '')) into v_swa from pg_proc p where p.oid = to_regprocedure('admin.fn_switch_application(bigint)');
  if v_swo <> '65ebd0e8d3f6d34fb9a41605a92d3835' and v_swo <> '6ae148e9deb23b87fc8c0642dfc824ef' then
    raise exception 'Rollback guard: admin.fn_switch_organization has been changed since 20260930280000 (current md5 %). Restoring the 20260930230000 body would overwrite that change.', v_swo;
  end if;
  if v_swa <> '855b740212ba3b733f5579510fa6bc7f' and v_swa <> '28eef609b52a35385b1411107a40fd30' then
    raise exception 'Rollback guard: admin.fn_switch_application has been changed since 20260930280000 (current md5 %). Restoring the 20260930230000 body would overwrite that change.', v_swa;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_eff from pg_proc p where p.oid = to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)');
  select md5(replace(p.prosrc, E'\r', '')) into v_org from pg_proc p where p.oid = to_regprocedure('admin.fn_caller_organization_id()');
  if v_eff is null or v_org is null then
    raise exception 'Rollback guard: the RBAC engine functions do not exist.';
  end if;
  if v_eff <> 'b3ab35c70d508a14f09499c99d296419' and v_eff <> 'f5d817c1920188190b07d871506d3a0a' then
    raise exception 'Rollback guard: admin.fn_effective_interface_privileges has been changed since 20260930280000 (current md5 %). Restoring the 20260930230000 body would overwrite that change.', v_eff;
  end if;
  if v_org <> '128e5f92d3cb0593ec2a6531cd6668a7' and v_org <> 'a97d0e2c7c011d7ac022fed922865d64' then
    raise exception 'Rollback guard: admin.fn_caller_organization_id has been changed since 20260930280000 (current md5 %). Restoring the 20260930230000 body would overwrite that change.', v_org;
  end if;
  if to_regprocedure('wfo.fn_my_profile()') is not null or to_regprocedure('wfo.fn_assignable_roles()') is not null then
    raise exception 'Rollback order: roll back 20260930300000 (and 290000) first -- their functions call the guard being dropped.';
  end if;
  select c into v_cfg from pg_roles r, unnest(coalesce(r.rolconfig, '{}'::text[])) c where r.rolname = 'authenticator' and c like 'pgrst.db_pre_request=%' limit 1;
  if v_cfg = 'pgrst.db_pre_request=admin.fn_pre_request_guard' then
    begin
      execute 'alter role authenticator reset pgrst.db_pre_request';
    exception when insufficient_privilege then
      raise warning 'Rollback: this session may not ALTER ROLE authenticator; reset pgrst.db_pre_request by hand BEFORE dropping the hook function, or every API request will fail.';
      raise exception 'Rollback stopped: the pre-request hook still points at a function this file drops.';
    end;
  elsif v_cfg is not null then
    raise warning 'Rollback: pgrst.db_pre_request is set to % (not ours); left untouched.', v_cfg;
  end if;
end $$;

-- PART C2's six (five confirmed forced-password-change bypasses added to this migration after it was first drafted): each guard accepts
-- EITHER the exact pre-audit body OR the guarded body this migration wrote.
do $$
declare
  v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_update_own_profile(text,text,text,text,timestamptz)');
  if v_md5 is null then raise exception 'Rollback guard: admin.fn_update_own_profile(text,text,text,text,timestamptz) does not exist.'; end if;
  if v_md5 <> '351657518c96947a49b433a17e740ef9' and v_md5 <> '61781ad591363327dcea851d73f50949' then
    raise exception 'Rollback guard: admin.fn_update_own_profile has been changed since 20260930280000 (current md5 %). Restoring the pre-audit body would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_set_organization_status(bigint,boolean,text)');
  if v_md5 is null then raise exception 'Rollback guard: admin.fn_set_organization_status(bigint,boolean,text) does not exist.'; end if;
  if v_md5 <> '9db48ab84095651a4f36e1cd378ecf15' and v_md5 <> '405a6022011281136ebabfeb8ec61f83' then
    raise exception 'Rollback guard: admin.fn_set_organization_status has been changed since 20260930280000 (current md5 %). Restoring the pre-audit body would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)');
  if v_md5 is null then raise exception 'Rollback guard: admin.fn_save_organization_application(...) does not exist.'; end if;
  if v_md5 <> '25b4bbec522e5e9525f9fa6c57ab0b27' and v_md5 <> 'a991aa8a9953a281f440e28e9e70a4a8' then
    raise exception 'Rollback guard: admin.fn_save_organization_application has been changed since 20260930280000 (current md5 %). Restoring the pre-audit body would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)');
  if v_md5 is null then raise exception 'Rollback guard: admin.fn_onboard_organization(...) does not exist.'; end if;
  if v_md5 <> 'a9c40e0caa7930950ad081be6a55b6ce' and v_md5 <> '70c99aae6e74636213f5a054e6150460' then
    raise exception 'Rollback guard: admin.fn_onboard_organization has been changed since 20260930280000 (current md5 %). Restoring the pre-audit body would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])');
  if v_md5 is null then raise exception 'Rollback guard: admin.fn_complete_organization_onboarding(...) does not exist.'; end if;
  if v_md5 <> '52d534336b54a9981b7bce6016d9b57a' and v_md5 <> 'a5a9dfdd7ad3d60294f4d2f0e9b2d29c' then
    raise exception 'Rollback guard: admin.fn_complete_organization_onboarding has been changed since 20260930280000 (current md5 %). Restoring the pre-audit body would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_update_my_profile_photo(text,timestamptz)');
  if v_md5 is null then raise exception 'Rollback guard: wfo.fn_update_my_profile_photo(text,timestamptz) does not exist.'; end if;
  if v_md5 <> '711b88233dda30a1df74906bec8a5d82' and v_md5 <> '7cc8a4e27e5e5b69b203652d11966500' then
    raise exception 'Rollback guard: wfo.fn_update_my_profile_photo has been changed since 20260930280000 (current md5 %). Restoring the pre-audit body would overwrite that change.', v_md5;
  end if;
end $$;

do $$
declare r record;
begin
  for r in select schemaname as s, tablename as t from pg_policies where policyname = 'must_change_password_guard' and schemaname in ('admin', 'wfo', 'mfin', 'storage') loop
    execute format('drop policy if exists must_change_password_guard on %I.%I', r.s, r.t);
  end loop;
end $$;

-- The 20260930230000 bodies, verbatim.
create or replace function admin.fn_effective_interface_privileges(p_auth_user_id uuid, p_organization_id bigint)
returns table(interface_id bigint, privilege_id bigint)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with provisioned as materialized (
    select a.application_id
    from admin.application a
    where admin.fn_effective_organization_application(p_organization_id, a.application_id)
  ),
  admin_holder as materialized (
    select admin.fn_user_holds_admin_role(p_auth_user_id) as is_admin
  ),
  granted as (
    select distinct ur.interface_id, rip.privilege_id
    from admin.user_role ur
    join admin.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    join admin.application_interface ai
      on ai.interface_id = ur.interface_id
    join provisioned pv
      on pv.application_id = ai.application_id
    where ur.auth_user_id = p_auth_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ),
  effective as (
    select g.interface_id, g.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    where p.privilege_code <> 'FULL_ACCESS'
    union
    select g.interface_id, cp.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    where p.privilege_code = 'FULL_ACCESS'
    union
    -- Phase 1 Item F: a platform ADMIN's blanket CRUD grant used to require only that the
    -- ORGANIZATION was active -- not that the APPLICATION was actually provisioned to it. That let an
    -- admin resolve full privileges on, e.g., MFIN interfaces inside an organization MFIN was never
    -- provisioned to, purely because MFIN exists globally and is active somewhere. The join to
    -- "provisioned" (which also runs the ancestor-ceiling check) is what closes that.
    select ai.interface_id, cp.privilege_id
    from admin.application_interface ai
    join provisioned pv
      on pv.application_id = ai.application_id
    cross join admin.privilege cp
    cross join admin_holder h
    where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
      and ai.status = true
      and h.is_admin
  )
  select distinct e.interface_id, e.privilege_id
  from effective e
  where admin.fn_is_organization_effectively_active(p_organization_id);
$function$;

create or replace function admin.fn_caller_organization_id()
returns bigint
language sql
stable
set search_path to 'admin', 'auth', 'pg_temp'
as $function$
  SELECT COALESCE(
    (SELECT uc.active_organization_id FROM admin.user_context uc WHERE uc.auth_user_id = auth.uid()),
    (SELECT uo.organization_id FROM admin.user_organization uo
       WHERE uo.auth_user_id = auth.uid() AND uo.is_primary = true AND uo.status = true
       LIMIT 1)
  )
$function$;

create or replace function admin.fn_switch_organization(p_organization_id bigint)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_is_member boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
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

create or replace function admin.fn_switch_application(p_application_id bigint)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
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

-- PART C2's six, pre-audit bodies verbatim.
create or replace function admin.fn_update_own_profile(
  p_first_name text,
  p_last_name text,
  p_display_name text,
  p_profile_image_path text,
  p_profile_image_updated_at timestamptz
)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
begin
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
$$;

CREATE OR REPLACE FUNCTION admin.fn_set_organization_status(
  p_organization_id bigint,
  p_status boolean,
  p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
declare
  v_caller_id bigint;
  v_before jsonb;
  v_org admin.organization%rowtype;
  v_audit_id bigint;
begin
  v_caller_id := admin.fn_caller_user_id();
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_organization_id is null or p_status is null then
    raise exception 'An organization and a status are required.';
  end if;

  -- Impact/preview, computed BEFORE the write (previous_status is what it says).
  v_before := admin.fn_organization_status_impact(p_organization_id);

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if (v_before ->> 'current_status')::boolean is not distinct from p_status then
    -- No-op: still audited, so a "Save Changes" that doesn't touch status never
    -- fires the trigger's authorization path unnecessarily, but an explicit
    -- Activate/Deactivate on a status that already matches is a no-op worth a
    -- clear answer rather than a silent success.
    return v_before || jsonb_build_object('changed', false, 'previous_status', v_org.status, 'new_status', p_status);
  end if;

  update admin.organization set status = p_status where organization_id = p_organization_id;

  insert into admin.organization_status_audit
    (organization_id, organization_code, organization_name, actor_user_id,
     previous_status, new_status, reason, descendant_count, affected_user_count)
  values
    (p_organization_id, v_org.organization_code, v_org.organization_name, v_caller_id,
     v_org.status, p_status, p_reason,
     coalesce((v_before ->> 'descendant_count')::int, 0),
     coalesce((v_before ->> 'affected_user_count')::int, 0))
  returning organization_status_audit_id into v_audit_id;

  return admin.fn_organization_status_impact(p_organization_id)
    || jsonb_build_object('changed', true, 'previous_status', v_org.status, 'new_status', p_status, 'audit_reference', v_audit_id);
end;
$$;

create or replace function admin.fn_save_organization_application(
  p_organization_application_id uuid,
  p_organization_id bigint,
  p_application_id bigint,
  p_status boolean,
  p_is_default boolean,
  p_provisioned_at timestamptz,
  p_launch_settings jsonb
)
returns setof admin.organization_application
language plpgsql
security invoker
set search_path = admin, pg_temp
as $$
declare
  v_id uuid;
  v_existing admin.organization_application%rowtype;
  v_default boolean := coalesce(p_is_default, false) and coalesce(p_status, true);
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_organization_id is null or p_application_id is null then raise exception 'Organization and application are required.'; end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then raise exception 'Organization does not exist.'; end if;
  if not exists (select 1 from admin.application where application_id = p_application_id) then raise exception 'Application does not exist.'; end if;

  perform pg_advisory_xact_lock(p_organization_id);

  if p_organization_application_id is null then
    if exists (select 1 from admin.organization_application where organization_id = p_organization_id and application_id = p_application_id) then
      raise exception 'This organization already has that application.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and status = true and is_default = true;
    end if;
    insert into admin.organization_application
      (organization_id, application_id, status, provisioned_at, provisioned_by, is_default, launch_settings, created_by, updated_by)
    values
      (p_organization_id, p_application_id, coalesce(p_status, true), coalesce(p_provisioned_at, now()), auth.uid(), v_default, coalesce(p_launch_settings, '{}'::jsonb), auth.uid(), auth.uid())
    returning organization_application_id into v_id;
  else
    select * into v_existing from admin.organization_application where organization_application_id = p_organization_application_id for update;
    if not found then raise exception 'Organization application does not exist.'; end if;
    if v_existing.organization_id <> p_organization_id or v_existing.application_id <> p_application_id then
      raise exception 'Organization and application cannot be changed after provisioning.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and organization_application_id <> p_organization_application_id and status = true and is_default = true;
    end if;
    update admin.organization_application
    set status = coalesce(p_status, true), is_default = v_default,
        launch_settings = coalesce(p_launch_settings, launch_settings), updated_at = now(), updated_by = auth.uid()
    where organization_application_id = p_organization_application_id;
    v_id := p_organization_application_id;
  end if;

  return query select * from admin.organization_application where organization_application_id = v_id;
end;
$$;

CREATE OR REPLACE FUNCTION admin.fn_onboard_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text DEFAULT 'OPERATING_ENTITY'::text, p_country_id bigint DEFAULT NULL::bigint, p_state_id bigint DEFAULT NULL::bigint, p_city_id bigint DEFAULT NULL::bigint, p_time_zone text DEFAULT NULL::text, p_currency_code text DEFAULT NULL::text, p_currency_symbol text DEFAULT NULL::text, p_application_ids bigint[] DEFAULT '{}'::bigint[], p_admin_auth_user_id uuid DEFAULT NULL::uuid, p_admin_email text DEFAULT NULL::text, p_admin_display_name text DEFAULT NULL::text, p_admin_first_name text DEFAULT NULL::text, p_admin_last_name text DEFAULT NULL::text, p_admin_phone text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
DECLARE
    v_actor_id        bigint;
    v_org             jsonb;
    v_new_org_id      bigint;
    v_org_admin_role  bigint;
    v_new_user_id     bigint;
    v_user_code       text;
    v_email           text := lower(btrim(coalesce(p_admin_email, '')));
    v_assigned        jsonb := '{}'::jsonb;
    v_audit_id        bigint;
    v_app_id          bigint;
BEGIN
    -- ══ 1. CALLER, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═══════════════
    v_actor_id := admin.fn_caller_user_id();
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'No active app user found for the current session.';
    END IF;

    -- ══ 2. THE LOGIN IDENTITY MUST ALREADY EXIST ═════════════════════════════
    IF p_admin_auth_user_id IS NULL THEN
        RAISE EXCEPTION 'A login identity is required. The Auth user must be created before this routine is called.';
    END IF;
    IF v_email = '' THEN
        RAISE EXCEPTION 'An administrator email address is required.';
    END IF;
    IF p_admin_display_name IS NULL OR btrim(p_admin_display_name) = '' THEN
        RAISE EXCEPTION 'An administrator display name is required.';
    END IF;

    -- ══ 3. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE lower(email) = v_email) THEN
        RAISE EXCEPTION 'An app user with the email % already exists.', v_email;
    END IF;
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE auth_user_id = p_admin_auth_user_id) THEN
        RAISE EXCEPTION 'That login identity is already linked to an app user.';
    END IF;

    -- ══ 4. THE ORGANIZATION ═══════════════════════════════════════════════
    v_org := admin.fn_provision_organization(
        p_parent_organization_id, p_organization_code, p_organization_name, p_organization_type,
        p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol,
        p_application_ids
    );
    v_new_org_id     := (v_org ->> 'organization_id')::bigint;
    v_org_admin_role := (v_org ->> 'org_admin_role_id')::bigint;

    IF v_new_org_id IS NULL THEN
        RAISE EXCEPTION 'Organization creation did not return an organization_id.';
    END IF;
    IF v_org_admin_role IS NULL THEN
        RAISE EXCEPTION 'The global ORG_ADMIN template is missing or inactive.';
    END IF;

    -- ══ 5. THE FIRST ORGANIZATION ADMINISTRATOR'S PROFILE ═══════════════════
    v_new_user_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
    v_user_code   := 'USR' || lpad(v_new_user_id::text, 6, '0');

    INSERT INTO admin.app_user (
        user_id, user_code, auth_user_id, organization_id,
        email, display_name, first_name, last_name, phone,
        status, account_state, created_by_user_id, activated_at
    ) VALUES (
        v_new_user_id, v_user_code, p_admin_auth_user_id, v_new_org_id,
        v_email, btrim(p_admin_display_name),
        nullif(btrim(coalesce(p_admin_first_name, '')), ''), nullif(btrim(coalesce(p_admin_last_name, '')), ''),
        nullif(btrim(coalesce(p_admin_phone, '')), ''),
        true, 'ACTIVE', v_actor_id, now()
    );

    -- ══ 6. MEMBERSHIP -- REQUIRED BEFORE fn_assign_access WILL DO ANYTHING ══
    -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED. This raw INSERT would have violated the new NOT NULL
    --    on admin.user_organization.auth_user_id and failed the whole onboarding transaction. The value is
    --    the same login written to app_user.auth_user_id in step 5 above -- both halves of the pair, from
    --    the same source, in the same statement group.
    INSERT INTO admin.user_organization (user_id, auth_user_id, organization_id, status, is_primary)
    VALUES (v_new_user_id, p_admin_auth_user_id, v_new_org_id, true, true);

    -- ══ 7. ORG_ADMIN, THROUGH THE EXISTING ROUTINE ═══════════════════════════
    v_assigned := admin.fn_assign_access(ARRAY[v_new_user_id], ARRAY[v_new_org_id], v_org_admin_role);

    -- ⚠️ 20260930220000: SECOND PASS OF THE SHARED PER-APPLICATION GRANT, NOW THAT ORG_ADMIN
    --    EXISTS. fn_provision_organization's own pass (step 4, inside itself) ran before this
    --    user existed and granted nothing to anyone -- calling the exact same routine again here,
    --    after the founding Organization Administrator is assigned, is what actually gets them
    --    MFIN_ADMIN/WFO_ADMIN/DRUTHIAI_ADMIN for whatever they requested at signup, immediately,
    --    in the same transaction. Same function, not a second implementation.
    IF p_application_ids IS NOT NULL AND array_length(p_application_ids, 1) IS NOT NULL THEN
        FOREACH v_app_id IN ARRAY p_application_ids LOOP
            PERFORM admin.fn_grant_application_admin_access_core(v_new_org_id, v_app_id);
        END LOOP;
    END IF;

    -- ══ 8. AUDIT ══════════════════════════════════════════════════════════
    INSERT INTO admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
    VALUES
        ('ASSIGN', v_actor_id, v_new_user_id, auth.uid(), p_admin_auth_user_id, v_new_org_id, v_org_admin_role,
         '{}', ARRAY[v_org_admin_role], coalesce((v_assigned ->> 'rows_created')::int, 0))
    RETURNING access_change_audit_id INTO v_audit_id;

    RETURN v_org || jsonb_build_object(
        'admin_user_id',   v_new_user_id,
        'admin_user_code', v_user_code,
        'admin_role_id',   v_org_admin_role,
        'access',          v_assigned,
        'audit_reference', v_audit_id
    );
END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_complete_organization_onboarding(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text, p_application_ids bigint[])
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

  -- The canonical tenant organization is created by the D2-owned primitive, which resolves
  -- the platform provider internally, writes parent_organization_id itself, and takes
  -- display_order as the next position among the PROVIDER'S CHILDREN under a
  -- transaction-scoped advisory lock. Code/name normalisation, the required-field guards
  -- and the duplicate-code refusal moved with it and are unchanged in wording.
  --
  -- ⚠️ A SCALAR ASSIGNMENT, NEVER A PREDICATE. fn_create_tenant_organization is VOLATILE;
  --    placing it in a WHERE clause would have PostgreSQL evaluate it once per scanned row,
  --    and the second evaluation fails with "Organization code X is already in use".
  --
  -- ⚠️ NO GRANT IS NEEDED AND NONE IS MADE. The primitive is executable by postgres only.
  --    This function is SECURITY DEFINER owned by postgres, and EXECUTE on a nested call is
  --    checked against the definer, not the session role. authenticated and service_role
  --    still cannot reach the primitive directly.
  --
  -- Same transaction, so onboarding stays atomic: if the membership, role or application
  -- provisioning below fails, the organization row rolls back with the whole call.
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

  -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED (v_caller_auth_id = auth.uid(), the same login this
  --    function selected app_user by above). This is the self-service signup path; the raw INSERT would
  --    have violated the new NOT NULL.
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status)
  values (v_user_id, v_caller_auth_id, v_org_id, true, true);

  v_default_application_id := p_application_ids[1];

  -- ⚠️ MOVED HERE, AND THE ORDER IS AN INTEGRITY REQUIREMENT, NOT A PREFERENCE.
  --    admin.role carries trg_protect_role_scope, whose function refuses any
  --    organization-owned role whose (organization_id, application_id) pair is not
  --    ALREADY provisioned in admin.organization_application with status true. This
  --    exact block used to run three statements later, so every signup failed at the
  --    role INSERT with "Application % is not provisioned to organization %." — the
  --    trigger was correct and onboarding was writing in the wrong order.
  --
  --    ⚠️ THE TRIGGER IS NOT WEAKENED, DEFERRED OR BYPASSED, AND MUST NOT BE. It is a
  --       real invariant: a role may not grant access to an application the
  --       organization does not hold. The write order moved to satisfy it.
  --
  --    This is the SAME statement, relocated — not a second provisioning path. There
  --    is exactly one INSERT into admin.organization_application in this function, and
  --    the probe asserts that.
  --
  --    v_default_application_id is already assigned above, so is_default is computed
  --    from the same value the role INSERT is about to use.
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

  -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED (same reason as the membership INSERT above).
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

create or replace function wfo.fn_update_my_profile_photo(p_path text, p_updated_at timestamptz default now())
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_updated integer;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  update wfo.wfo_employee
  set profile_image_path = p_path,
      profile_image_updated_at = p_updated_at,
      updated_by = v_user_id,
      updated_at = now()
  where app_user_id = v_user_id;

  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'No employee record is linked to the current session.';
  end if;
end;
$function$;

drop function if exists admin.fn_pre_request_guard();
drop function if exists admin.fn_session_must_change_password();

do $$
begin
  if to_regprocedure('admin.fn_session_must_change_password()') is not null or to_regprocedure('admin.fn_pre_request_guard()') is not null then
    raise exception 'Post-condition failed: a 280000 function survived the rollback.';
  end if;
  if exists (select 1 from pg_policies where policyname = 'must_change_password_guard') then
    raise exception 'Post-condition failed: a must_change_password_guard policy survived the rollback.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = 'f5d817c1920188190b07d871506d3a0a')
     or not exists (select 1 from pg_proc p where p.oid = 'admin.fn_caller_organization_id()'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = 'a97d0e2c7c011d7ac022fed922865d64') then
    raise exception 'Post-condition failed: the RBAC engine is not back at its 20260930230000 bodies.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'admin.fn_switch_organization(bigint)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '6ae148e9deb23b87fc8c0642dfc824ef')
     or not exists (select 1 from pg_proc p where p.oid = 'admin.fn_switch_application(bigint)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '28eef609b52a35385b1411107a40fd30') then
    raise exception 'Post-condition failed: the switch routines are not back at their 20260930230000 bodies.';
  end if;
  if not exists (select 1 from pg_proc p where p.oid = 'admin.fn_update_own_profile(text,text,text,text,timestamptz)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '61781ad591363327dcea851d73f50949')
     or not exists (select 1 from pg_proc p where p.oid = 'admin.fn_set_organization_status(bigint,boolean,text)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '405a6022011281136ebabfeb8ec61f83')
     or not exists (select 1 from pg_proc p where p.oid = 'admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = 'a991aa8a9953a281f440e28e9e70a4a8')
     or not exists (select 1 from pg_proc p where p.oid = 'admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '70c99aae6e74636213f5a054e6150460')
     or not exists (select 1 from pg_proc p where p.oid = 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = 'a5a9dfdd7ad3d60294f4d2f0e9b2d29c')
     or not exists (select 1 from pg_proc p where p.oid = 'wfo.fn_update_my_profile_photo(text,timestamptz)'::regprocedure and md5(replace(p.prosrc, E'\r', '')) = '7cc8a4e27e5e5b69b203652d11966500') then
    raise exception 'Post-condition failed: one of the six PART C2 functions is not back at its pre-audit body.';
  end if;
end $$;

commit;

notify pgrst, 'reload config';

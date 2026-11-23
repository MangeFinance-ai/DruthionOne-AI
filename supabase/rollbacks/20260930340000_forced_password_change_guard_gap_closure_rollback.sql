-- Rollback for 20260930340000_forced_password_change_guard_gap_closure.sql.
--
-- Restores admin.fn_update_own_profile, admin.fn_set_organization_status, admin.fn_save_organization_application, admin.fn_onboard_organization
-- and admin.fn_complete_organization_onboarding to their exact pre-20260930340000 bodies (md5-guarded: a function changed since 20260930340000
-- was applied is refused, not overwritten). No table, policy, grant or trigger is touched -- 20260930340000 added nothing but the five function
-- bodies, so there is nothing else to remove.
--
-- Safe to run when 20260930340000 was never applied: every guard accepts either body.

begin;

do $$
declare v_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_update_own_profile(text,text,text,text,timestamptz)');
  if v_md5 is null then raise exception 'Rollback guard 20260930340000: admin.fn_update_own_profile(text,text,text,text,timestamptz) does not exist.'; end if;
  if v_md5 <> '351657518c96947a49b433a17e740ef9' and v_md5 <> '61781ad591363327dcea851d73f50949' then
    raise exception 'Rollback guard 20260930340000: admin.fn_update_own_profile has been changed since 20260930340000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_set_organization_status(bigint,boolean,text)');
  if v_md5 is null then raise exception 'Rollback guard 20260930340000: admin.fn_set_organization_status(bigint,boolean,text) does not exist.'; end if;
  if v_md5 <> '9db48ab84095651a4f36e1cd378ecf15' and v_md5 <> '405a6022011281136ebabfeb8ec61f83' then
    raise exception 'Rollback guard 20260930340000: admin.fn_set_organization_status has been changed since 20260930340000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)');
  if v_md5 is null then raise exception 'Rollback guard 20260930340000: admin.fn_save_organization_application(...) does not exist.'; end if;
  if v_md5 <> '25b4bbec522e5e9525f9fa6c57ab0b27' and v_md5 <> 'a991aa8a9953a281f440e28e9e70a4a8' then
    raise exception 'Rollback guard 20260930340000: admin.fn_save_organization_application has been changed since 20260930340000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)');
  if v_md5 is null then raise exception 'Rollback guard 20260930340000: admin.fn_onboard_organization(...) does not exist.'; end if;
  if v_md5 <> 'a9c40e0caa7930950ad081be6a55b6ce' and v_md5 <> '70c99aae6e74636213f5a054e6150460' then
    raise exception 'Rollback guard 20260930340000: admin.fn_onboard_organization has been changed since 20260930340000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])');
  if v_md5 is null then raise exception 'Rollback guard 20260930340000: admin.fn_complete_organization_onboarding(...) does not exist.'; end if;
  if v_md5 <> '52d534336b54a9981b7bce6016d9b57a' and v_md5 <> 'a5a9dfdd7ad3d60294f4d2f0e9b2d29c' then
    raise exception 'Rollback guard 20260930340000: admin.fn_complete_organization_onboarding has been changed since 20260930340000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ---- the five functions, pre-20260930340000 bodies verbatim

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

commit;

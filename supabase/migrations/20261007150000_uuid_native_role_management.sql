-- Druthion One -- STAGE 4c of the admin.app_user decommissioning: role definition, enablement and retirement on Auth UUIDs. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
--   fn_create_role_and_assign: NEW overload taking p_auth_user_ids uuid[] (the bigint overload is dropped in the cleanup migration).
--   fn_enable_role_for_organization / fn_disable_role_for_organization / fn_retire_role / fn_hard_delete_role / fn_save_role_grants / fn_protect_role_scope: rewritten in place.
--
-- ⚠️ A LIVE DEFECT THIS FIXES (found while reading the bodies on 2026-10-06): fn_enable_role_for_organization and fn_disable_role_for_organization wrote the caller's
--    LEGACY BIGINT id into admin.organization_role.created_by / updated_by, which are UUID columns, and declared the UUID organization_role_id as bigint. Both functions
--    therefore fail with a type error on the first call. They now stamp auth.uid() and use uuid variables.
-- Comment-only lines whose subject was the numeric-id plumbing are not carried over; every other line is the live body.
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_assign_access(uuid[],bigint[],bigint)') is null then raise exception '20261007150000 requires migration 20261007140000. Nothing was changed.'; end if;
end $pre$;

CREATE OR REPLACE FUNCTION admin.fn_enable_role_for_organization(p_organization_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_existing_id uuid;
  v_existing_status boolean;
  v_new_id uuid;
  v_outcome text;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if p_role_id is null then
    raise exception 'A role is required.';
  end if;
  select * into v_role from admin.role where role_id = p_role_id and status = true;
  if not found then
    raise exception 'Role % is unknown or inactive.', p_role_id;
  end if;
  if not exists (select 1 from admin.organization o where o.organization_id = p_organization_id and o.status = true) then
    raise exception 'Organization % is unknown or inactive.', p_organization_id;
  end if;
  if not admin.fn_can_create_role(p_organization_id, v_role.application_id) then
    raise exception 'You do not have permission to enable role % for organization %.', p_role_id, p_organization_id
      using errcode = '42501';
  end if;
  if not admin.fn_effective_organization_application(p_organization_id, v_role.application_id) then
    raise exception 'Application % is not provisioned to organization %.', v_role.application_id, p_organization_id;
  end if;
  select organization_role_id, status into v_existing_id, v_existing_status
  from admin.organization_role
  where organization_id = p_organization_id and role_id = p_role_id;
  if found and v_existing_status = true then
    v_outcome := 'already_enabled';
    v_new_id := v_existing_id;
  elsif found then
    update admin.organization_role
    set status = true, updated_at = now(), updated_by = v_caller_auth
    where organization_role_id = v_existing_id;
    v_outcome := 'reactivated';
    v_new_id := v_existing_id;
  else
    insert into admin.organization_role (organization_id, role_id, status, created_by, updated_by)
    values (p_organization_id, p_role_id, true, v_caller_auth, v_caller_auth)
    returning organization_role_id into v_new_id;
    v_outcome := 'enabled';
  end if;
  return jsonb_build_object(
    'organization_role_id', v_new_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'outcome', v_outcome
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_disable_role_for_organization(p_organization_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_row_id uuid;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % is unknown.', p_role_id;
  end if;
  if not admin.fn_can_create_role(p_organization_id, v_role.application_id) then
    raise exception 'You do not have permission to disable role % for organization %.', p_role_id, p_organization_id
      using errcode = '42501';
  end if;
  update admin.organization_role
  set status = false, updated_at = now(), updated_by = v_caller_auth
  where organization_id = p_organization_id and role_id = p_role_id and status = true
  returning organization_role_id into v_row_id;
  return jsonb_build_object(
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'outcome', case when v_row_id is null then 'already_disabled' else 'disabled' end
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_hard_delete_role(p_role_id bigint, p_confirmation text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_eligibility jsonb;
  v_correlation_id text;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent role deletion.';
  end if;
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    return jsonb_build_object('role_id', p_role_id, 'outcome', 'already_removed');
  end if;
  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to delete role %.', p_role_id using errcode = '42501';
  end if;
  v_eligibility := admin.fn_can_hard_delete_role(p_role_id);
  if not (v_eligibility ->> 'eligible')::boolean then
    raise exception 'Role % cannot be permanently deleted: %', v_role.role_code, (v_eligibility -> 'reasons')::text
      using errcode = '23503';
  end if;
  begin
    delete from admin.role_application where role_id = p_role_id;
    delete from admin.organization_role where role_id = p_role_id;
    delete from admin.role_interface_privilege where role_id = p_role_id;
    delete from admin.role where role_id = p_role_id;
  exception
    when foreign_key_violation then
      v_correlation_id := 'role-delete-' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISS') || '-' || substr(md5(random()::text), 1, 8);
      raise warning 'role-hard-delete-fk-violation correlation_id=% role_id=% role_code=% detail=%',
        v_correlation_id, p_role_id, v_role.role_code, sqlerrm;
      raise exception 'Role % could not be permanently deleted: an unaccounted-for dependency blocked it. This means admin.fn_can_hard_delete_role itself needs to be extended for this dependency -- it is not a data problem you can retry your way past. Reference: %.', v_role.role_code, v_correlation_id
        using errcode = '23503';
  end;
  insert into admin.access_change_audit (action, organization_id, role_id, created_at, actor_auth_user_id)
  values ('REMOVE', v_role.organization_id, null, now(), v_caller_auth);
  return jsonb_build_object('role_id', p_role_id, 'role_code', v_role.role_code, 'outcome', 'deleted');
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_retire_role(p_role_id bigint, p_confirmation text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_rows_user_role integer := 0;
  v_rows_org_role integer := 0;
  v_rows_interface integer := 0;
  v_orgs_affected integer := 0;
  v_employees_affected integer := 0;
  v_audit_id bigint;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_confirmation is distinct from 'RETIRE' then
    raise exception 'Type RETIRE exactly to confirm this role retirement.';
  end if;
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % was not found.', p_role_id;
  end if;
  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to retire role %.', p_role_id using errcode = '42501';
  end if;
  if admin.fn_is_platform_protected_role(p_role_id) then
    raise exception 'Role % is platform-protected and cannot be retired.', v_role.role_code using errcode = '42501';
  end if;
  if v_role.status = false then
    return jsonb_build_object(
      'role_id', p_role_id, 'outcome', 'already_retired',
      'organizations_affected', 0, 'employees_affected', 0,
      'rows_deactivated_user_role', 0, 'rows_deactivated_organization_role', 0, 'rows_deactivated_interface_grants', 0
    );
  end if;
  select count(distinct organization_id) into v_orgs_affected from admin.user_role where role_id = p_role_id and status = true;
  select count(distinct auth_user_id) into v_employees_affected from admin.user_role where role_id = p_role_id and status = true and auth_user_id is not null;
  update admin.role set status = false, updated_at = now(), updated_by_auth_user_id = v_caller_auth
  where role_id = p_role_id;
  update admin.user_role set status = false, deactivated_at = now()
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_user_role = row_count;
  update admin.organization_role set status = false, updated_at = now(), updated_by = v_caller_auth
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_org_role = row_count;
  update admin.role_interface_privilege set status = false, updated_at = now(), updated_by_auth_user_id = v_caller_auth
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_interface = row_count;
  insert into admin.access_change_audit
    (action, organization_id, role_id, rows_deactivated, created_at, actor_auth_user_id)
  values
    ('RETIRE_ROLE', v_role.organization_id, p_role_id,
     v_rows_user_role + v_rows_org_role + v_rows_interface, now(), v_caller_auth)
  returning access_change_audit_id into v_audit_id;
  return jsonb_build_object(
    'role_id', p_role_id,
    'outcome', 'retired',
    'audit_reference', v_audit_id,
    'organizations_affected', v_orgs_affected,
    'employees_affected', v_employees_affected,
    'rows_deactivated_user_role', v_rows_user_role,
    'rows_deactivated_organization_role', v_rows_org_role,
    'rows_deactivated_interface_grants', v_rows_interface
  );
end;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_save_role_grants(p_role_id bigint, p_insert jsonb, p_delete_ids bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_role_org_id bigint;
    v_role_code text;

    v_added integer := 0;
    v_removed integer := 0;

    v_sync jsonb;

BEGIN

    -- ================================================================
    -- 1. CALLER
    -- ================================================================

    IF auth.uid() IS NULL OR NOT admin.fn_auth_account_usable(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;


    -- ================================================================
    -- 2. ROLE
    -- ================================================================

    SELECT
        r.organization_id,
        r.role_code

    INTO
        v_role_org_id,
        v_role_code

    FROM admin.role r

    WHERE r.role_id = p_role_id
      AND r.status = true;


    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;
    END IF;


    -- ================================================================
    -- 3. GLOBAL/SYSTEM ROLES
    --
    -- ADMIN and ORGANIZATION_OWNER have organization_id = NULL.
    --
    -- Customers must never edit these templates.
    -- ================================================================

    IF v_role_org_id IS NULL
       AND NOT admin.fn_is_confirmed_administrator()
    THEN

        RAISE EXCEPTION
            'System roles may only be modified by a Platform Administrator.';

    END IF;


    -- ================================================================
    -- 4. AUTHORIZATION
    --
    -- We require UPDATE because this operation modifies the role's
    -- grant definition.
    -- ================================================================

    IF NOT admin.fn_can_manage_role_interface_privilege(
        p_role_id,
        'UPDATE'
    )
    THEN

        RAISE EXCEPTION
            'You do not have permission to modify grants for role %.',
            p_role_id;

    END IF;


    -- ================================================================
    -- 5. PROTECT GLOBAL ADMIN
    --
    -- fn_sync_role_holders intentionally refuses ADMIN synchronization.
    --
    -- For now ADMIN grants remain platform-bootstrap managed rather
    -- than editable through this generic RPC.
    -- ================================================================

    IF v_role_code = 'ADMIN' THEN

        RAISE EXCEPTION
            'ADMIN grants cannot be modified through fn_save_role_grants().';

    END IF;


    -- ================================================================
    -- 6. VALIDATE p_insert TYPE
    -- ================================================================

    IF p_insert IS NOT NULL
       AND jsonb_typeof(p_insert) <> 'array'
    THEN

        RAISE EXCEPTION
            'p_insert must be a JSON array.';

    END IF;


    -- ================================================================
    -- 7. VALIDATE INSERT JSON STRUCTURE
    --
    -- Expected:
    --
    -- [
    --   {
    --     "interface_id": 18,
    --     "privilege_id": 1
    --   }
    -- ]
    -- ================================================================

    IF p_insert IS NOT NULL
       AND jsonb_array_length(p_insert) > 0
       AND EXISTS (

           SELECT 1

           FROM jsonb_array_elements(p_insert) elem

           WHERE NOT (elem ? 'interface_id')
              OR NOT (elem ? 'privilege_id')

              OR (elem->>'interface_id')
                    !~ '^[0-9]+$'

              OR (elem->>'privilege_id')
                    !~ '^[0-9]+$'
       )
    THEN

        RAISE EXCEPTION
            'Every inserted grant must contain numeric interface_id and privilege_id.';

    END IF;


    -- ================================================================
    -- 8. VALIDATE PRIVILEGES
    -- ================================================================

    IF p_insert IS NOT NULL
       AND jsonb_array_length(p_insert) > 0
       AND EXISTS (

           SELECT 1

           FROM jsonb_array_elements(p_insert) elem

           LEFT JOIN admin.privilege pr
             ON pr.privilege_id =
                (elem->>'privilege_id')::bigint

            AND pr.status = true

           WHERE pr.privilege_id IS NULL

              OR pr.privilege_code NOT IN (
                  'FULL_ACCESS',
                  'CREATE',
                  'READ',
                  'UPDATE',
                  'DELETE'
              )
       )
    THEN

        RAISE EXCEPTION
            'One or more requested privileges are invalid or inactive.';

    END IF;


    -- ================================================================
    -- 9. VALIDATE EVERY INSERTED INTERFACE AGAINST ROLE SCOPE
    --
    -- Step 7O validator proves:
    --
    --   role active
    --   interface active
    --   module/application active
    --   application provisioned to role organization
    --   role_application exists
    -- ================================================================

    IF p_insert IS NOT NULL
       AND jsonb_array_length(p_insert) > 0
       AND EXISTS (

           SELECT 1

           FROM jsonb_array_elements(p_insert) elem

           WHERE NOT admin.fn_is_valid_role_interface(
               p_role_id,
               (elem->>'interface_id')::bigint
           )
       )
    THEN

        RAISE EXCEPTION
            'One or more interfaces cannot be granted to this role.';

    END IF;


    -- ================================================================
    -- 10. VALIDATE DELETE IDS
    --
    -- Every requested ID must actually belong to p_role_id.
    --
    -- This prevents a caller from passing another role's grant ID.
    -- ================================================================

    IF p_delete_ids IS NOT NULL
       AND array_length(p_delete_ids, 1) IS NOT NULL
       AND EXISTS (

           SELECT 1

           FROM unnest(p_delete_ids) requested(grant_id)

           WHERE NOT EXISTS (

               SELECT 1

               FROM admin.role_interface_privilege rip

               WHERE rip.role_interface_privilege_id =
                     requested.grant_id

                 AND rip.role_id =
                     p_role_id
           )
       )
    THEN

        RAISE EXCEPTION
            'One or more requested grant IDs do not belong to role %.',
            p_role_id;

    END IF;


    -- ================================================================
    -- 11. DELETE REQUESTED GRANTS
    -- ================================================================

    IF p_delete_ids IS NOT NULL
       AND array_length(p_delete_ids, 1) IS NOT NULL
    THEN

        DELETE FROM admin.role_interface_privilege rip

        WHERE rip.role_id = p_role_id

          AND rip.role_interface_privilege_id =
              ANY(p_delete_ids);


        GET DIAGNOSTICS
            v_removed = ROW_COUNT;

    END IF;


    -- ================================================================
    -- 12. INSERT NEW GRANTS
    --
    -- Avoid duplicates explicitly.
    -- ================================================================

    IF p_insert IS NOT NULL
       AND jsonb_array_length(p_insert) > 0
    THEN

        INSERT INTO admin.role_interface_privilege (
            role_id,
            interface_id,
            privilege_id,
            effect,
            status
        )

        SELECT DISTINCT
            p_role_id,
            (elem->>'interface_id')::bigint,
            (elem->>'privilege_id')::bigint,
            'ALLOW',
            true

        FROM jsonb_array_elements(p_insert) elem

        WHERE NOT EXISTS (

            SELECT 1

            FROM admin.role_interface_privilege existing

            WHERE existing.role_id =
                  p_role_id

              AND existing.interface_id =
                  (elem->>'interface_id')::bigint

              AND existing.privilege_id =
                  (elem->>'privilege_id')::bigint

              AND existing.effect = 'ALLOW'

              AND existing.status = true
        );


        GET DIAGNOSTICS
            v_added = ROW_COUNT;

    END IF;


    -- ================================================================
    -- 13. SYNCHRONIZE HOLDERS
    --
    -- Uses hardened Step 7L implementation.
    -- ================================================================

    v_sync :=
        admin.fn_sync_role_holders(
            p_role_id
        );


    -- ================================================================
    -- 14. RESULT
    -- ================================================================

    RETURN
        v_sync

        || jsonb_build_object(
            'grants_added',
            v_added,

            'grants_removed',
            v_removed
        );

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_protect_role_scope()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

BEGIN

    -- ---------------------------------------------------------------
    -- Existing global/system role
    -- ---------------------------------------------------------------

    IF TG_OP = 'UPDATE'
       AND OLD.organization_id IS NULL
       AND NOT admin.fn_is_confirmed_administrator()
    THEN

        RAISE EXCEPTION
            'System roles may only be modified by a Platform Administrator.';

    END IF;


    -- ---------------------------------------------------------------
    -- Organization ownership cannot change for customer callers.
    -- ---------------------------------------------------------------

    IF TG_OP = 'UPDATE'
       AND NEW.organization_id
           IS DISTINCT FROM OLD.organization_id
       AND NOT admin.fn_is_confirmed_administrator()
    THEN

        RAISE EXCEPTION
            'Only a Platform Administrator may change role ownership.';

    END IF;


    -- ---------------------------------------------------------------
    -- Organization role's application must be provisioned.
    -- ---------------------------------------------------------------

    IF NEW.organization_id IS NOT NULL THEN

        IF NOT EXISTS (

            SELECT 1

            FROM admin.organization_application oa

            WHERE oa.organization_id =
                  NEW.organization_id

              AND oa.application_id =
                  NEW.application_id

              AND oa.status = true

        ) THEN

            RAISE EXCEPTION
                'Application % is not provisioned to organization %.',
                NEW.application_id,
                NEW.organization_id;

        END IF;

    END IF;


    -- ---------------------------------------------------------------
    -- Audit actor
    -- ---------------------------------------------------------------

    IF TG_OP = 'INSERT' THEN

        IF NEW.created_by_auth_user_id IS NULL THEN
            NEW.created_by_auth_user_id :=
                auth.uid();
        END IF;

    ELSE

        NEW.updated_by_auth_user_id :=
            auth.uid();

        NEW.updated_at :=
            now();

    END IF;


    RETURN NEW;

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_create_role_and_assign(p_organization_id bigint, p_application_id bigint, p_role_code text, p_role_name text, p_role_description text, p_grants jsonb, p_auth_user_ids uuid[] DEFAULT NULL::uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
DECLARE
    v_new_role_id bigint;
    v_normalized_code text;
    v_role_name text;
    v_grants_added integer := 0;
    v_assign_result jsonb :=
        jsonb_build_object(
            'users_processed', 0,
            'organizations_processed', 0,
            'rows_created', 0,
            'rows_skipped_existing', 0
        );
BEGIN
    IF auth.uid() IS NULL OR NOT admin.fn_auth_account_usable(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;
    IF p_organization_id IS NULL THEN
        RAISE EXCEPTION
            'An organization is required.';
    END IF;
    IF p_application_id IS NULL THEN
        RAISE EXCEPTION
            'An application is required.';
    END IF;
    IF NOT admin.fn_can_create_role(
        p_organization_id,
        p_application_id
    )
    THEN
        RAISE EXCEPTION
            'You do not have permission to create a role for organization % and application %.',
            p_organization_id,
            p_application_id;
    END IF;
    v_normalized_code :=
        upper(btrim(coalesce(p_role_code, '')));
    v_role_name :=
        btrim(coalesce(p_role_name, ''));
    IF v_normalized_code = '' THEN
        RAISE EXCEPTION
            'A role code is required.';
    END IF;
    IF v_role_name = '' THEN
        RAISE EXCEPTION
            'A role name is required.';
    END IF;
    IF v_normalized_code !~ '^[A-Z][A-Z0-9_]*$' THEN
        RAISE EXCEPTION
            'Role code must contain only uppercase letters, numbers, and underscores and must begin with a letter.';
    END IF;
    IF p_grants IS NULL
       OR jsonb_typeof(p_grants) <> 'array'
    THEN
        RAISE EXCEPTION
            'Interface grants must be a JSON array (use an empty array to create a role with no grants yet).';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE upper(r.role_code::text) =
              v_normalized_code
    )
    THEN
        RAISE EXCEPTION
            'A role with code % already exists.',
            v_normalized_code;
    END IF;
    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_grants) elem
        WHERE NOT (elem ? 'interface_id')
           OR NOT (elem ? 'privilege_id')
           OR (elem->>'interface_id')
                !~ '^[0-9]+$'
           OR (elem->>'privilege_id')
                !~ '^[0-9]+$'
    )
    THEN
        RAISE EXCEPTION
            'Every grant must contain numeric interface_id and privilege_id.';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_grants) elem
        LEFT JOIN admin.privilege pr
          ON pr.privilege_id =
             (elem->>'privilege_id')::bigint
         AND pr.status = true
        WHERE pr.privilege_id IS NULL
           OR pr.privilege_code NOT IN (
               'FULL_ACCESS',
               'CREATE',
               'READ',
               'UPDATE',
               'DELETE'
           )
    )
    THEN
        RAISE EXCEPTION
            'One or more requested privileges are invalid or inactive.';
    END IF;
    IF EXISTS (
        SELECT 1
        FROM jsonb_array_elements(p_grants) elem
        WHERE NOT EXISTS (
            SELECT 1
            FROM admin.application_interface ai
            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id =
                 ai.application_id
             AND am.status = true
            JOIN admin.application a
              ON a.application_id =
                 ai.application_id
             AND a.status = true
            WHERE ai.interface_id =
                  (elem->>'interface_id')::bigint
              AND ai.application_id =
                  p_application_id
              AND ai.status = true
        )
    )
    THEN
        RAISE EXCEPTION
            'One or more interfaces do not belong to the requested active application.';
    END IF;
    IF NOT EXISTS (
        SELECT 1
        FROM admin.organization_application oa
        WHERE oa.organization_id =
              p_organization_id
          AND oa.application_id =
              p_application_id
          AND oa.status = true
    )
    THEN
        RAISE EXCEPTION
            'Application % is not provisioned to organization %.',
            p_application_id,
            p_organization_id;
    END IF;
    IF p_auth_user_ids IS NOT NULL
       AND array_length(p_auth_user_ids, 1) IS NOT NULL
       AND EXISTS (
           SELECT 1
           FROM unnest(p_auth_user_ids) requested(auth_user_id)
           WHERE NOT EXISTS (
               SELECT 1
               FROM admin.user_organization uo
               WHERE uo.auth_user_id = requested.auth_user_id
                 AND admin.fn_auth_account_usable(requested.auth_user_id)
                 AND uo.organization_id =
                     p_organization_id
                 AND uo.status = true
           )
       )
    THEN
        RAISE EXCEPTION
            'Every assigned user must be an active member of the target organization.';
    END IF;
    INSERT INTO admin.role (
        role_code,
        role_name,
        role_description,
        organization_id,
        application_id,
        status,
        created_by_auth_user_id
    )
    VALUES (
        v_normalized_code,
        v_role_name,
        p_role_description,
        p_organization_id,
        p_application_id,
        true,
        auth.uid()
    )
    RETURNING role_id
    INTO v_new_role_id;
    INSERT INTO admin.organization_role (
        organization_id,
        role_id,
        status
    )
    VALUES (
        p_organization_id,
        v_new_role_id,
        true
    );
    INSERT INTO admin.role_application (
        role_id,
        application_id,
        status
    )
    VALUES (
        v_new_role_id,
        p_application_id,
        true
    );
    INSERT INTO admin.role_interface_privilege (
        role_id,
        interface_id,
        privilege_id,
        effect,
        status
    )
    SELECT DISTINCT
        v_new_role_id,
        (elem->>'interface_id')::bigint,
        (elem->>'privilege_id')::bigint,
        'ALLOW',
        true
    FROM jsonb_array_elements(p_grants) elem;
    GET DIAGNOSTICS
        v_grants_added = ROW_COUNT;
    IF jsonb_array_length(p_grants) > 0
       AND v_grants_added = 0
    THEN
        RAISE EXCEPTION
            'Failed to create role grants.';
    END IF;
    IF p_auth_user_ids IS NOT NULL
       AND array_length(p_auth_user_ids, 1) IS NOT NULL
    THEN
        v_assign_result :=
            admin.fn_assign_access(
                p_auth_user_ids,
                ARRAY[p_organization_id],
                v_new_role_id
            );
    END IF;
    RETURN
        jsonb_build_object(
            'role_id',
            v_new_role_id,
            'role_code',
            v_normalized_code,
            'organization_id',
            p_organization_id,
            'application_id',
            p_application_id,
            'grants_added',
            v_grants_added
        )
        || v_assign_result;
END;
$function$;

do $post$
begin
  if exists (select 1 from pg_proc p where p.pronamespace = 'admin'::regnamespace and p.proname in ('fn_enable_role_for_organization','fn_disable_role_for_organization','fn_retire_role','fn_hard_delete_role','fn_save_role_grants','fn_protect_role_scope','fn_create_role_and_assign')
             and p.prosrc ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id' and not (p.proname = 'fn_create_role_and_assign' and pg_get_function_identity_arguments(p.oid) like '%bigint[]%')) then
    raise exception '20261007150000 post-condition failed: a rewritten role function still references the legacy identity.';
  end if;
end $post$;
revoke all on function admin.fn_create_role_and_assign(bigint, bigint, text, text, text, jsonb, uuid[]) from public, anon;
grant execute on function admin.fn_create_role_and_assign(bigint, bigint, text, text, text, jsonb, uuid[]) to authenticated;
commit;
notify pgrst, 'reload schema';

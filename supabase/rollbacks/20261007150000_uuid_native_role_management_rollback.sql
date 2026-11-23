-- Rollback for 20261007150000_uuid_native_role_management.sql: restores the exact prior bodies (including the type-broken enable/disable bodies) and drops the uuid overload.
begin;
CREATE OR REPLACE FUNCTION admin.fn_enable_role_for_organization(p_organization_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_existing_id bigint;
  v_existing_status boolean;
  v_new_id bigint;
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

  -- ⚠️ THE SAME ORACLE admin.role's OWN role_insert/role_update RLS POLICIES USE. Enabling a role
  --    for an organization is the same authority as creating one there.
  if not admin.fn_can_create_role(p_organization_id, v_role.application_id) then
    raise exception 'You do not have permission to enable role % for organization %.', p_role_id, p_organization_id
      using errcode = '42501';
  end if;

  -- ⚠️ "WHERE ITS APPLICATION IS PROVISIONED" -- the literal requirement. Reuses the existing
  --    ancestor-aware entitlement oracle rather than re-deriving it here.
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
    set status = true, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
    where organization_role_id = v_existing_id;
    v_outcome := 'reactivated';
    v_new_id := v_existing_id;
  else
    insert into admin.organization_role (organization_id, role_id, status, created_by, updated_by)
    values (p_organization_id, p_role_id, true, admin.fn_legacy_user_id_for(v_caller_auth), admin.fn_legacy_user_id_for(v_caller_auth))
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
  v_row_id bigint;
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

  -- ⚠️ DEACTIVATE, NEVER DELETE -- and never touch existing admin.user_role grants. This only
  --    blocks FUTURE fn_assign_access calls for this (organization, role) pair; retroactively
  --    revoking access already granted is fn_remove_access's job, made deliberately, not a side
  --    effect of this one.
  update admin.organization_role
  set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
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
    -- ⚠️ 20260930359000: IDEMPOTENT. A role hard-deleted physically leaves no row to compare
    -- against, so a second call (a retry, a double-click) cannot be told apart from "never
    -- existed" -- both are answered the same safe way, never a raised exception.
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
    -- ⚠️ 20260930359000: THE SAFETY NET, NOT THE FIRST LINE OF DEFENSE. fn_can_hard_delete_role
    -- above is what SHOULD have already caught every real dependency -- reaching this handler
    -- means the oracle itself has a gap (exactly the bug class this migration closes). Rather than
    -- let a raw, uncaught foreign-key error reach the browser, it is captured with a correlation
    -- id an operator can find in the database logs, and the eligibility oracle is named
    -- explicitly as needing another look.
    when foreign_key_violation then
      v_correlation_id := 'role-delete-' || to_char(clock_timestamp(), 'YYYYMMDDHH24MISS') || '-' || substr(md5(random()::text), 1, 8);
      raise warning 'role-hard-delete-fk-violation correlation_id=% role_id=% role_code=% detail=%',
        v_correlation_id, p_role_id, v_role.role_code, sqlerrm;
      raise exception 'Role % could not be permanently deleted: an unaccounted-for dependency blocked it. This means admin.fn_can_hard_delete_role itself needs to be extended for this dependency -- it is not a data problem you can retry your way past. Reference: %.', v_role.role_code, v_correlation_id
        using errcode = '23503';
  end;

  -- ⚠️ 'REMOVE', NOT 'HARD_DELETE_ROLE'. admin.access_change_audit.action carries a CHECK
  -- constraint permitting only 'ASSIGN'/'REMOVE' (confirmed live; the identically-shaped
  -- app_audit.access_change_audit carries the same two-value constraint) -- 'HARD_DELETE_ROLE' has
  -- never been a legal value, so this INSERT has never once succeeded, live, for a real delete.
  -- Found while verifying this migration post-apply. A permanent role deletion is the ultimate
  -- access removal, so 'REMOVE' is the correct existing value, not a new one requiring a constraint
  -- change to an unrelated, already-applied table (out of scope for this migration). NOTE:
  -- admin.fn_retire_role (20260930356000, out of scope, unmodified here) inserts 'RETIRE_ROLE' into
  -- the same column and would hit the identical violation -- reported separately, not fixed here.
  insert into admin.access_change_audit (action, actor_user_id, organization_id, role_id, created_at, actor_auth_user_id)
  values ('REMOVE', admin.fn_legacy_user_id_for(v_caller_auth), v_role.organization_id, null, now(), v_caller_auth);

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

  -- ⚠️ SAME AUTHORITY AS role_delete's OWN RLS POLICY. For a global role this now requires
  --    provider-root context (20260930355000); for an organization-owned role, ROLES/DELETE in
  --    its OWNING organization -- never merely being a confirmed administrator switched into it.
  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to retire role %.', p_role_id using errcode = '42501';
  end if;

  -- ⚠️ PROTECTED ROLES CAN NEVER BE RETIRED, PERIOD -- not even by a confirmed System
  --    Administrator at provider root. This is the one check no authorization level bypasses.
  if admin.fn_is_platform_protected_role(p_role_id) then
    raise exception 'Role % is platform-protected and cannot be retired.', v_role.role_code using errcode = '42501';
  end if;

  -- ⚠️ IDEMPOTENT. Retiring an already-retired role is a no-op success, not an error -- a second
  --    click, or a retry after a dropped connection, must never raise or double-count.
  if v_role.status = false then
    return jsonb_build_object(
      'role_id', p_role_id, 'outcome', 'already_retired',
      'organizations_affected', 0, 'employees_affected', 0,
      'rows_deactivated_user_role', 0, 'rows_deactivated_organization_role', 0, 'rows_deactivated_interface_grants', 0
    );
  end if;

  select count(distinct organization_id) into v_orgs_affected from admin.user_role where role_id = p_role_id and status = true;
  select count(distinct auth_user_id) into v_employees_affected from admin.user_role where role_id = p_role_id and status = true and auth_user_id is not null;

  -- 1. Role inactive.
  update admin.role set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where role_id = p_role_id;

  -- 2. Retire every active user_role row this role granted, across every organization.
  update admin.user_role set status = false, deactivated_at = now()
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_user_role = row_count;

  -- 3. Deactivate organization_role enablements.
  update admin.organization_role set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_org_role = row_count;

  -- 4. Deactivate its interface grants.
  update admin.role_interface_privilege set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_interface = row_count;

  -- 5. Prevent new assignments: automatic. fn_assign_access requires both r.status = true and
  --    (for anything but the literal global ADMIN) an active organization_role row -- both are
  --    now false for this role, everywhere.

  -- 6 & 7. Employees, memberships, Auth users and audit rows: never touched by this function.
  --    Write ONE audit record for the retirement itself.
  insert into admin.access_change_audit
    (action, actor_user_id, organization_id, role_id, rows_deactivated, created_at, actor_auth_user_id)
  values
    ('RETIRE_ROLE', admin.fn_legacy_user_id_for(v_caller_auth), v_role.organization_id, p_role_id,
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
    v_caller_id bigint;
    v_role_org_id bigint;
    v_role_code text;

    v_added integer := 0;
    v_removed integer := 0;

    v_sync jsonb;

BEGIN

    -- ================================================================
    -- 1. CALLER
    -- ================================================================

    SELECT au.user_id
    INTO v_caller_id

    FROM admin.app_user au

    WHERE au.auth_user_id = auth.uid()
      AND au.status = true;


    IF v_caller_id IS NULL THEN
        RAISE EXCEPTION
            'No active app user found for the current session.';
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

        IF NEW.created_by IS NULL THEN
            NEW.created_by :=
                admin.fn_caller_user_id();
        END IF;

    ELSE

        NEW.updated_by :=
            admin.fn_caller_user_id();

        NEW.updated_at :=
            now();

    END IF;


    RETURN NEW;

END;
$function$;

drop function if exists admin.fn_create_role_and_assign(bigint, bigint, text, text, text, jsonb, uuid[]);
commit;
notify pgrst, 'reload schema';

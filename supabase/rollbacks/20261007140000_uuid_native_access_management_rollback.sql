-- Rollback for 20261007140000_uuid_native_access_management.sql: drops the UUID overloads and restores the two in-place bodies exactly.
begin;
drop function if exists admin.fn_assign_access(uuid[], bigint[], bigint);

drop function if exists admin.fn_remove_access(uuid, bigint, bigint);

drop function if exists admin.fn_set_user_role_assignment_status(uuid, bigint, bigint, boolean);

drop function if exists admin.fn_set_user_organization_membership_status(uuid, bigint, boolean);

CREATE OR REPLACE FUNCTION admin.fn_sync_role_holders(p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_caller_id bigint;

    v_role_code text;
    v_role_org_id bigint;

    v_added integer := 0;
    v_removed integer := 0;
    v_row_count integer;

    v_users_affected integer := 0;
    v_orgs_affected integer := 0;

    v_holder record;

BEGIN

    -- ================================================================
    -- 1. CALLER
    -- ================================================================

    -- ⚠️ 20260930230000 (Phase 1.1, D3/D4): the caller must be an ACTIVE ACCOUNT, not have a profile row.
    --    v_caller_id is a nullable compatibility value for user_role.assigned_by only.
    IF auth.uid() IS NULL OR NOT admin.fn_auth_user_is_active(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;

    v_caller_id := admin.fn_legacy_user_id_for(auth.uid());


    -- ================================================================
    -- 2. ROLE
    -- ================================================================

    SELECT
        r.role_code,
        r.organization_id
    INTO
        v_role_code,
        v_role_org_id

    FROM admin.role r

    WHERE r.role_id = p_role_id
      AND r.status = true;


    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;
    END IF;


    -- ================================================================
    -- 3. GLOBAL ADMIN MUST NEVER BE SYNCHRONIZED LIKE A NORMAL ROLE
    --
    -- ADMIN uses one deliberate DRUTHION_PLATFORM anchor.
    -- Expanding it into interface rows would undo Step 7C.
    -- ================================================================

    IF v_role_code = 'ADMIN' THEN

        IF NOT admin.fn_is_confirmed_administrator() THEN
            RAISE EXCEPTION
                'Only a confirmed System Administrator may manage ADMIN.';
        END IF;

        RAISE EXCEPTION
            'ADMIN is a global platform role and cannot be synchronized through fn_sync_role_holders().';

    END IF;


    -- ================================================================
    -- 4. COUNT CURRENT HOLDERS
    -- ================================================================

    SELECT
        count(DISTINCT ur.user_id),
        count(DISTINCT ur.organization_id)

    INTO
        v_users_affected,
        v_orgs_affected

    FROM admin.user_role ur

    WHERE ur.role_id = p_role_id
      AND ur.status = true;


    -- ================================================================
    -- 5. AUTHORIZATION
    --
    -- Platform Root:
    --     allowed globally.
    --
    -- Other callers:
    --     must have UPDATE permission in EVERY organization currently
    --     holding this role.
    -- ================================================================

    IF NOT admin.fn_is_confirmed_administrator() THEN

        IF EXISTS (

            SELECT 1

            FROM (
                SELECT DISTINCT ur.organization_id
                FROM admin.user_role ur
                WHERE ur.role_id = p_role_id
                  AND ur.status = true
            ) affected

            WHERE NOT (
                admin.fn_can_access_organization(
                    affected.organization_id
                )

                AND admin.fn_has_interface_privilege_in_org(
                    affected.organization_id,
                    ARRAY[
                        'ROLE_INTERFACES',
                        'ACCESS_ROLE_PERMISSIONS'
                    ],
                    'UPDATE'
                )
            )

        ) THEN

            RAISE EXCEPTION
                'You do not have permission to synchronize this role in every affected organization.';

        END IF;

    END IF;


    -- ================================================================
    -- 6. PROCESS EACH EXISTING HOLDER
    --
    -- A holder is represented by:
    --
    --     user_id + organization_id + role_id
    --
    -- For each holder we rebuild the materialized interface rows from
    -- the role definition, but ONLY where:
    --
    --   * user explicitly belongs to organization
    --   * role enabled for organization
    --   * application provisioned
    --   * role authorized for application
    --   * interface/module/application active and consistent
    -- ================================================================

    FOR v_holder IN

        SELECT DISTINCT
            ur.user_id,
            ur.auth_user_id,
            ur.organization_id

        FROM admin.user_role ur

        WHERE ur.role_id = p_role_id

    LOOP

        -- ------------------------------------------------------------
        -- If holder relationship itself is no longer valid, remove
        -- active materialized rows for that holder.
        -- ------------------------------------------------------------

        -- ⚠️ 20260930230000 (Phase 1.1, D4): holder must be an active ACCOUNT (Auth-side + the deny-only
        --    legacy deactivation flag), keyed on the Auth UUID the row already carries.
        IF NOT admin.fn_auth_user_is_active(v_holder.auth_user_id)

        OR NOT EXISTS (
            SELECT 1
            FROM admin.user_organization uo
            WHERE uo.user_id = v_holder.user_id
              AND uo.organization_id = v_holder.organization_id
              AND uo.status = true
        )

        OR NOT EXISTS (
            SELECT 1
            FROM admin.organization_role oro
            WHERE oro.organization_id = v_holder.organization_id
              AND oro.role_id = p_role_id
              AND oro.status = true
        )

        THEN

            DELETE FROM admin.user_role ur

            WHERE ur.user_id = v_holder.user_id
              AND ur.organization_id = v_holder.organization_id
              AND ur.role_id = p_role_id;

            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;

            v_removed :=
                v_removed + v_row_count;

            CONTINUE;

        END IF;


        -- ============================================================
        -- 7. ADD MISSING VALID INTERFACES
        -- ============================================================

        -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id AND assigned_by_auth_user_id ADDED. This raw INSERT
        --    would have violated the new NOT NULL on admin.user_role.auth_user_id and broken role sync.
        INSERT INTO admin.user_role (
            user_id,
            auth_user_id,
            role_id,
            organization_id,
            application_id,
            module_id,
            interface_id,
            status,
            assigned_by,
            assigned_by_auth_user_id
        )

        SELECT
            v_holder.user_id,
            v_holder.auth_user_id,
            p_role_id,
            v_holder.organization_id,
            ai.application_id,
            ai.module_id,
            ai.interface_id,
            true,
            v_caller_id,
            auth.uid()

        FROM admin.role_interface_privilege rip

        JOIN admin.application_interface ai
          ON ai.interface_id = rip.interface_id
         AND ai.status = true

        JOIN admin.application_module am
          ON am.module_id = ai.module_id
         AND am.application_id = ai.application_id
         AND am.status = true

        JOIN admin.application a
          ON a.application_id = ai.application_id
         AND a.status = true

        JOIN admin.organization_application oa
          ON oa.organization_id =
             v_holder.organization_id
         AND oa.application_id =
             ai.application_id
         AND oa.status = true

        JOIN admin.role_application ra
          ON ra.role_id = p_role_id
         AND ra.application_id =
             ai.application_id
         AND ra.status = true

        WHERE rip.role_id = p_role_id
          AND rip.status = true
          AND rip.effect = 'ALLOW'

          AND admin.fn_is_valid_user_role_assignment(
              v_holder.user_id,
              p_role_id,
              v_holder.organization_id,
              ai.application_id,
              ai.module_id,
              ai.interface_id
          )

          AND NOT EXISTS (
              SELECT 1

              FROM admin.user_role existing

              WHERE existing.user_id =
                    v_holder.user_id

                AND existing.organization_id =
                    v_holder.organization_id

                AND existing.role_id =
                    p_role_id

                AND existing.interface_id =
                    ai.interface_id

                AND existing.status = true
          );


        GET DIAGNOSTICS
            v_row_count = ROW_COUNT;

        v_added :=
            v_added + v_row_count;


        -- ============================================================
        -- 8. REMOVE MATERIALIZED ROWS THAT ARE NO LONGER VALID
        --
        -- This handles:
        --   removed role grants
        --   disabled interfaces
        --   unprovisioned applications
        --   removed role_application
        --   mismatched application/module/interface data
        -- ============================================================

        DELETE FROM admin.user_role ur

        WHERE ur.user_id =
              v_holder.user_id

          AND ur.organization_id =
              v_holder.organization_id

          AND ur.role_id =
              p_role_id

          AND NOT admin.fn_is_valid_user_role_assignment(
              ur.user_id,
              ur.role_id,
              ur.organization_id,
              ur.application_id,
              ur.module_id,
              ur.interface_id
          );


        GET DIAGNOSTICS
            v_row_count = ROW_COUNT;

        v_removed :=
            v_removed + v_row_count;

    END LOOP;


    -- ================================================================
    -- 9. RETURN
    -- ================================================================

    RETURN jsonb_build_object(
        'role_id',
        p_role_id,

        'rows_added',
        v_added,

        'rows_removed',
        v_removed,

        'users_affected',
        COALESCE(v_users_affected, 0),

        'organizations_affected',
        COALESCE(v_orgs_affected, 0)
    );

END;
$function$;

CREATE OR REPLACE FUNCTION admin.fn_grant_application_admin_access_core(p_organization_id bigint, p_application_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_role_code text;
  v_role_id bigint;
  v_org_admin_ids bigint[];
  v_assign_result jsonb;
  v_caller_id bigint;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if not (
    admin.fn_is_confirmed_administrator()
    or admin.fn_can_create_organization(
         (select o.parent_organization_id from admin.organization o where o.organization_id = p_organization_id)
       )
  ) then
    raise exception 'You are not authorized to grant application administrator access in organization %.', p_organization_id;
  end if;

  -- Nullable compatibility value for access_change_audit.actor_user_id; never an authorization input (D3).
  v_caller_id := admin.fn_legacy_user_id_for(auth.uid());

  if not exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true
  ) then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'Application is not actively provisioned to this organization.');
  end if;

  select a.default_admin_role_code into v_role_code from admin.application a where a.application_id = p_application_id;
  if v_role_code is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'No administrator role is configured for this application.');
  end if;

  select role_id into v_role_id from admin.role where role_code = v_role_code and organization_id is null and status = true;
  if v_role_id is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'The configured administrator role template is missing or inactive.');
  end if;

  -- Enable the template for this organization -- the same opt-in admin.fn_assign_access already
  -- reads for every ordinary role; never cloned, never duplicated per organization.
  insert into admin.organization_role (organization_id, role_id, status)
  select p_organization_id, v_role_id, true
  where not exists (select 1 from admin.organization_role where organization_id = p_organization_id and role_id = v_role_id);

  select array_agg(distinct ur.user_id) into v_org_admin_ids
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
  join admin.user_organization uo
    on uo.auth_user_id = ur.auth_user_id and uo.organization_id = ur.organization_id and uo.status = true
  where ur.organization_id = p_organization_id and ur.status = true
    and admin.fn_auth_user_is_active(ur.auth_user_id);

  if v_org_admin_ids is null or array_length(v_org_admin_ids, 1) is null then
    return jsonb_build_object('admin_role_id', v_role_id, 'org_admins_granted', 0, 'note', 'No active Organization Admin was found for this organization yet.');
  end if;

  -- admin.fn_assign_access owns every rule about what may be materialized (active membership,
  -- active provisioning, role_application, no duplicate rows) -- none of it is reimplemented here,
  -- and it is naturally idempotent: retrying this whole routine skips rows it already created.
  v_assign_result := admin.fn_assign_access(v_org_admin_ids, ARRAY[p_organization_id], v_role_id);

  -- ⚠️ Phase 1.1: AUDITED ONLY WHEN SOMETHING WAS GRANTED. This routine is idempotent by design (a retry re-runs
  --    it and fn_assign_access skips rows that exist), so an unconditional audit insert wrote a new "ASSIGN, 0 rows"
  --    audit record on every retry and every no-op pass. An ASSIGN audit row now means rows were created.
  if coalesce((v_assign_result ->> 'rows_created')::int, 0) > 0 then
    insert into admin.access_change_audit
      (action, actor_user_id, target_user_id, actor_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
    values
      ('ASSIGN', v_caller_id, null, auth.uid(), p_organization_id, v_role_id, '{}', ARRAY[v_role_id], (v_assign_result ->> 'rows_created')::int);
  end if;

  return jsonb_build_object(
    'admin_role_id', v_role_id,
    'org_admins_granted', array_length(v_org_admin_ids, 1),
    'assign_result', v_assign_result
  );
end;
$function$;

drop function if exists admin.fn_can_reset_user_credentials(uuid);
commit;
notify pgrst, 'reload schema';

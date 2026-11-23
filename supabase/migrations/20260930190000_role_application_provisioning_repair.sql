-- ============================================================================
-- Role Application / Organization Role provisioning repair
--
-- ⚠️ ROOT CAUSE OF BOTH "Unable to save application grants" AND "Unable to
--    create user role grant". Confirmed live against role_id 31 (MFINADMIN,
--    organization_id 3 "Druthion Operations", application_id 4 "MFIN"):
--    created through Roles -> New Role (a plain INSERT into admin.role, see
--    role.service.ts::createRole), which never inserted the matching
--    admin.role_application / admin.organization_role rows.
--
--    admin.fn_is_valid_role_interface (called by fn_save_role_grants) and
--    admin.fn_is_valid_user_role_assignment (called by fn_assign_access's
--    materialization JOIN and by the user_role_insert RLS policy) both
--    require a role_application row for every organization-owned role
--    before ANY interface can be granted or assigned through it. With no
--    role_application row, every interface is rejected, so:
--      * Access Control -> Role Permissions -> Save always failed with
--        "One or more interfaces cannot be granted to this role."
--      * Assigning that role to a user always materialized zero rows
--        (fn_assign_access), or was rejected outright by RLS if the old
--        raw-insert User Role Grant form was used instead.
--
--    A live audit (admin.role, 4 rows total) found the same gap on role_id 2
--    (PLATFORM_ADMINISTRATOR, organization_id 2) too -- missing
--    role_application despite having organization_role. This migration
--    backfills every existing organization-owned role from its own
--    role.application_id (the one application a role already belongs to,
--    NOT NULL on the table) and closes the gap at the source in
--    fn_create_role_and_assign so it cannot recur for roles created through
--    that RPC. role.service.ts::createRole (the plain "New Role" form) is
--    repaired separately on the frontend to call this RPC for
--    organization-scoped roles instead of inserting admin.role alone --
--    see src/features/roles/services/role.service.ts.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Backfill: every organization-owned role gets an organization_role row
--    (role enabled for the organization it belongs to) and a role_application
--    row (role authorized for the application it belongs to), if missing.
--    Idempotent: guarded by NOT EXISTS, safe to re-run.
-- ----------------------------------------------------------------------------
insert into admin.organization_role (organization_id, role_id, status)
select r.organization_id, r.role_id, true
from admin.role r
where r.organization_id is not null
  and not exists (
    select 1 from admin.organization_role oro
    where oro.organization_id = r.organization_id
      and oro.role_id = r.role_id
  );

insert into admin.role_application (role_id, application_id, status)
select r.role_id, r.application_id, true
from admin.role r
where r.organization_id is not null
  and not exists (
    select 1 from admin.role_application ra
    where ra.role_id = r.role_id
      and ra.application_id = r.application_id
  );

-- ----------------------------------------------------------------------------
-- 2. fn_create_role_and_assign: allow creating a role with no initial grants
--    (p_grants = '[]'::jsonb) and no initial assignment (p_user_ids = null),
--    so "create a custom role" can be its own step before "configure its
--    permissions" -- the workflow the Access Control screens already assume.
--    Previously an empty p_grants array was rejected outright at step 4, so
--    every role created this way had to already carry its final grant set,
--    which nothing in the UI does. Same signature, same every other rule
--    (authorization, code validation, provisioning check, organization_role +
--    role_application creation) -- verbatim from the live definition except
--    the two grant-emptiness checks below, each marked.
-- ============================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_create_role_and_assign"("p_organization_id" bigint, "p_application_id" bigint, "p_role_code" "text", "p_role_name" "text", "p_role_description" "text", "p_grants" "jsonb", "p_user_ids" bigint[] DEFAULT NULL::bigint[]) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $_$

DECLARE
    v_caller_id bigint;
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
    -- 2. REQUIRED SCOPE
    -- ================================================================

    IF p_organization_id IS NULL THEN
        RAISE EXCEPTION
            'An organization is required.';
    END IF;


    IF p_application_id IS NULL THEN
        RAISE EXCEPTION
            'An application is required.';
    END IF;


    -- ================================================================
    -- 3. AUTHORIZATION
    --
    -- Uses Step 7N:
    --   * Platform Root allowed
    --   * customer must control organization
    --   * customer needs ROLES CREATE
    --   * application must be active/provisioned
    -- ================================================================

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


    -- ================================================================
    -- 4. INPUT VALIDATION
    -- ================================================================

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


    -- Keep codes predictable and safe.
    IF v_normalized_code !~ '^[A-Z][A-Z0-9_]*$' THEN

        RAISE EXCEPTION
            'Role code must contain only uppercase letters, numbers, and underscores and must begin with a letter.';

    END IF;


    -- ⚠️ 20260930190000: NO LONGER REJECTS AN EMPTY ARRAY. p_grants must
    --    still be a JSON array (never null, never a scalar) -- that part of
    --    the guard is unchanged -- but an empty array is now a legitimate
    --    "create the role now, grant its interfaces later through Access
    --    Control -> Role Permissions" call, not a malformed one. Step 14
    --    below carries the matching half of this change.
    IF p_grants IS NULL
       OR jsonb_typeof(p_grants) <> 'array'
    THEN

        RAISE EXCEPTION
            'Interface grants must be a JSON array (use an empty array to create a role with no grants yet).';

    END IF;


    -- ================================================================
    -- 5. GLOBAL ROLE CODE UNIQUENESS
    --
    -- Current schema has UNIQUE(role_code), so preserve it.
    -- ================================================================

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


    -- ================================================================
    -- 6. VALIDATE GRANT JSON STRUCTURE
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


    -- ================================================================
    -- 7. PRIVILEGES MUST BE ACTIVE + RECOGNIZED
    -- ================================================================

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


    -- ================================================================
    -- 8. EVERY INTERFACE MUST BELONG TO THE REQUESTED APPLICATION
    --
    -- Also verifies:
    --   application active
    --   module active
    --   interface active
    -- ================================================================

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


    -- ================================================================
    -- 9. APPLICATION MUST STILL BE PROVISIONED
    --
    -- Re-check immediately before mutation.
    -- ================================================================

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


    -- ================================================================
    -- 10. OPTIONAL USERS MUST ALREADY BELONG TO TARGET ORGANIZATION
    -- ================================================================

    IF p_user_ids IS NOT NULL
       AND array_length(p_user_ids, 1) IS NOT NULL
       AND EXISTS (

           SELECT 1

           FROM unnest(p_user_ids) requested(user_id)

           WHERE NOT EXISTS (

               SELECT 1

               FROM admin.app_user au

               JOIN admin.user_organization uo
                 ON uo.user_id = au.user_id

               WHERE au.user_id =
                     requested.user_id

                 AND au.status = true

                 AND uo.organization_id =
                     p_organization_id

                 AND uo.status = true
           )
       )
    THEN

        RAISE EXCEPTION
            'Every assigned user must be an active member of the target organization.';

    END IF;


    -- ================================================================
    -- 11. CREATE ORGANIZATION-OWNED ROLE
    -- ================================================================

    INSERT INTO admin.role (
        role_code,
        role_name,
        role_description,
        organization_id,
        application_id,
        status,
        created_by
    )

    VALUES (
        v_normalized_code,
        v_role_name,
        p_role_description,
        p_organization_id,
        p_application_id,
        true,
        v_caller_id
    )

    RETURNING role_id
    INTO v_new_role_id;


    -- ================================================================
    -- 12. ENABLE ROLE FOR ORGANIZATION
    -- ================================================================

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


    -- ================================================================
    -- 13. AUTHORIZE ROLE FOR APPLICATION
    -- ================================================================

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


    -- ================================================================
    -- 14. CREATE GRANTS
    --
    -- DISTINCT prevents duplicate JSON entries from creating duplicate
    -- role grants.
    -- ================================================================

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


    -- ⚠️ 20260930190000: ONLY A FAILED NON-EMPTY REQUEST IS AN ERROR NOW.
    --    p_grants = '[]' legitimately inserts zero rows -- that used to be
    --    indistinguishable from "9 grants requested, all 9 silently failed
    --    to insert" and both raised. Matches the relaxed step 4 guard above.
    IF jsonb_array_length(p_grants) > 0
       AND v_grants_added = 0
    THEN

        RAISE EXCEPTION
            'Failed to create role grants.';

    END IF;


    -- ================================================================
    -- 15. OPTIONAL ASSIGNMENT
    --
    -- Calls hardened Step 7K function.
    -- ================================================================

    IF p_user_ids IS NOT NULL
       AND array_length(p_user_ids, 1) IS NOT NULL
    THEN

        v_assign_result :=
            admin.fn_assign_access(
                p_user_ids,
                ARRAY[p_organization_id],
                v_new_role_id
            );

    END IF;


    -- ================================================================
    -- 16. RETURN
    -- ================================================================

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
$_$;


ALTER FUNCTION "admin"."fn_create_role_and_assign"("p_organization_id" bigint, "p_application_id" bigint, "p_role_code" "text", "p_role_name" "text", "p_role_description" "text", "p_grants" "jsonb", "p_user_ids" bigint[]) OWNER TO "postgres";

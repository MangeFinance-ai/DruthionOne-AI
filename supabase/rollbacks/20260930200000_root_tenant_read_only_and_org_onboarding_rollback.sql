-- ============================================================================
-- Rollback: 20260930200000_root_tenant_read_only_and_org_onboarding
--
-- Restores fn_effective_interface_privileges, fn_all_active_interfaces_as_grants,
-- fn_can_create_role, fn_can_manage_role, fn_can_manage_role_interface_privilege,
-- fn_can_manage_user_organization and fn_assign_access to their exact prior bodies (ROOT's
-- unconditional bypass everywhere it can enter, restored), and drops the two functions this
-- migration added (fn_organization_has_no_role_holders, fn_onboard_organization). Does not touch
-- any organization, app_user, user_organization, user_role, or access_change_audit row created by
-- fn_onboard_organization while it was live -- those are real records, not migration state.
-- ============================================================================

DROP FUNCTION IF EXISTS "admin"."fn_onboard_organization"(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[], uuid, text, text, text, text, text);
DROP FUNCTION IF EXISTS "admin"."fn_organization_has_no_role_holders"(bigint);


CREATE OR REPLACE FUNCTION "admin"."fn_effective_interface_privileges"("p_user_id" bigint, "p_organization_id" bigint) RETURNS TABLE("interface_id" bigint, "privilege_id" bigint)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  with granted as (
    select distinct ur.interface_id, rip.privilege_id
    from admin.user_role ur
    join admin.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    where ur.user_id = p_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ),
  effective as (
    -- arm 1 -- explicit same-organization grants. UNCHANGED.
    select g.interface_id, g.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    where p.privilege_code <> 'FULL_ACCESS'
    union
    -- arm 2 -- FULL_ACCESS expansion. UNCHANGED.
    select g.interface_id, cp.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    where p.privilege_code = 'FULL_ACCESS'
    union
    -- arm 3 -- Platform Root implicit expansion, now full CRUD on every
    -- active interface of every active application, in any organization
    -- Root administers.
    select ai.interface_id, cp.privilege_id
    from admin.application_interface ai
    join admin.application a
      on a.application_id = ai.application_id
     and a.status = true
    cross join admin.privilege cp
    where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
      and ai.status = true
      and admin.fn_user_holds_admin_role(p_user_id)
      and exists (
        select 1 from admin.organization o
        where o.organization_id = p_organization_id
          and o.status = true
      )
  )
  select distinct e.interface_id, e.privilege_id
  from effective e;
$$;


CREATE OR REPLACE FUNCTION "admin"."fn_all_active_interfaces_as_grants"("p_organization_id" bigint) RETURNS TABLE("interface_id" bigint, "privilege_id" bigint)
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select ai.interface_id, cp.privilege_id
  from admin.application_interface ai
  join admin.application a
    on a.application_id = ai.application_id
   and a.status = true
  cross join admin.privilege cp
  where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    and ai.status = true
    and admin.fn_is_confirmed_administrator_in_org(p_organization_id);
$$;


CREATE OR REPLACE FUNCTION "admin"."fn_can_create_role"("p_organization_id" bigint, "p_application_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    case
      when p_organization_id is null then admin.fn_is_confirmed_administrator()
      when admin.fn_is_confirmed_administrator_in_org(p_organization_id) then true
      else
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ROLES'], 'CREATE')
        and exists (select 1 from admin.application a where a.application_id = p_application_id and a.status = true)
        and exists (select 1 from admin.organization_application oa where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true)
    end;
$$;


CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_role"("p_role_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and (
            admin.fn_is_confirmed_administrator_in_org(r.organization_id)
            or admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLES'], upper(p_privilege_code))
          )
        )
      )
  );
$$;


CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_role_interface_privilege"("p_role_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select exists (
    select 1
    from admin.role r
    where r.role_id = p_role_id
      and r.status = true
      and (
        (r.organization_id is null and admin.fn_is_confirmed_administrator())
        or (
          r.organization_id is not null
          and admin.fn_can_access_organization(r.organization_id)
          and (
            admin.fn_is_confirmed_administrator_in_org(r.organization_id)
            or admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], upper(p_privilege_code))
          )
        )
      )
  );
$$;


CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_user_organization"("p_organization_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    p_organization_id is not null
    and (
      admin.fn_is_confirmed_administrator_in_org(p_organization_id)
      or (
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['APP_USERS', 'ACCESS_CONTROL'], upper(p_privilege_code))
      )
    );
$$;


CREATE OR REPLACE FUNCTION "admin"."fn_assign_access"("p_user_ids" bigint[], "p_organization_ids" bigint[], "p_role_id" bigint) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$

DECLARE
    v_caller_id bigint;

    v_user_id bigint;
    v_org_id bigint;

    v_created_total integer := 0;
    v_skipped_total integer := 0;
    v_row_count integer;

    v_invalid_user_ids bigint[];
    v_invalid_org_ids bigint[];

BEGIN

    -- ================================================================
    -- 1. INPUT VALIDATION
    -- ================================================================

    IF p_user_ids IS NULL
       OR array_length(p_user_ids, 1) IS NULL
    THEN
        RAISE EXCEPTION
            'At least one app user is required.';
    END IF;


    IF p_organization_ids IS NULL
       OR array_length(p_organization_ids, 1) IS NULL
    THEN
        RAISE EXCEPTION
            'At least one organization is required.';
    END IF;


    IF p_role_id IS NULL THEN
        RAISE EXCEPTION
            'A role is required.';
    END IF;


    -- ================================================================
    -- 2. CALLER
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
    -- 3. ROLE MUST EXIST
    -- ================================================================

    IF NOT EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.status = true
    ) THEN

        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;

    END IF;


    -- ================================================================
    -- 4. ADMIN CAN ONLY BE ASSIGNED BY GLOBAL ADMIN
    -- ================================================================

    IF EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.role_code = 'ADMIN'
          AND r.status = true
    )
    AND NOT admin.fn_user_holds_admin_role(v_caller_id)
    THEN

        RAISE EXCEPTION
            'Only a confirmed System Administrator may assign the ADMIN role.';

    END IF;


    -- ================================================================
    -- 5. VALIDATE USERS
    -- ================================================================

    SELECT array_agg(DISTINCT u)
    INTO v_invalid_user_ids

    FROM unnest(p_user_ids) AS x(u)

    WHERE NOT EXISTS (
        SELECT 1
        FROM admin.app_user au
        WHERE au.user_id = u
          AND au.status = true
    );


    IF v_invalid_user_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested users are invalid or inactive.'
        USING DETAIL =
            jsonb_build_object(
                'rejected_user_ids',
                v_invalid_user_ids
            )::text;

    END IF;


    -- ================================================================
    -- 6. VALIDATE ORGANIZATIONS
    -- ================================================================

    SELECT array_agg(DISTINCT o)
    INTO v_invalid_org_ids

    FROM unnest(p_organization_ids) AS x(o)

    WHERE NOT EXISTS (
        SELECT 1
        FROM admin.organization org
        WHERE org.organization_id = o
          AND org.status = true
    );


    IF v_invalid_org_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested organizations are invalid or inactive.'
        USING DETAIL =
            jsonb_build_object(
                'rejected_organization_ids',
                v_invalid_org_ids
            )::text;

    END IF;


    -- ================================================================
    -- 7. PROCESS EACH TARGET ORGANIZATION
    -- ================================================================

    FOREACH v_org_id IN ARRAY p_organization_ids
    LOOP

        -- ------------------------------------------------------------
        -- Caller must administer THIS organization.
        -- ------------------------------------------------------------

        IF NOT (
            admin.fn_is_confirmed_administrator()

            OR (
                admin.fn_can_access_organization(v_org_id)

                AND admin.fn_has_interface_privilege_in_org(
                    v_org_id,
                    ARRAY[
                        'USER_ROLES',
                        'ACCESS_ASSIGNMENTS',
                        'ACCESS_USER_ASSIGNMENTS'
                    ],
                    'CREATE'
                )
            )
        )
        THEN

            RAISE EXCEPTION
                'You do not have permission to assign access in organization %.',
                v_org_id;

        END IF;


        -- ------------------------------------------------------------
        -- Role must be enabled for THIS organization.
        --
        -- ADMIN anchor is the only exception.
        -- ------------------------------------------------------------

        IF NOT EXISTS (
            SELECT 1

            FROM admin.role r

            WHERE r.role_id = p_role_id
              AND r.role_code = 'ADMIN'
              AND r.organization_id IS NULL
              AND admin.fn_is_confirmed_administrator()
        )
        AND NOT EXISTS (
            SELECT 1

            FROM admin.organization_role oro

            WHERE oro.organization_id = v_org_id
              AND oro.role_id = p_role_id
              AND oro.status = true
        )
        THEN

            RAISE EXCEPTION
                'Role % is not enabled for organization %.',
                p_role_id,
                v_org_id;

        END IF;


        -- ============================================================
        -- 8. PROCESS EACH USER
        -- ============================================================

        FOREACH v_user_id IN ARRAY p_user_ids
        LOOP

            -- --------------------------------------------------------
            -- Ordinary assignments require explicit membership.
            --
            -- ADMIN anchor is handled separately below.
            -- --------------------------------------------------------

            IF NOT EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
            )
            AND NOT EXISTS (
                SELECT 1

                FROM admin.user_organization uo

                WHERE uo.user_id = v_user_id
                  AND uo.organization_id = v_org_id
                  AND uo.status = true
            )
            THEN

                RAISE EXCEPTION
                    'User % is not an active member of organization %.',
                    v_user_id,
                    v_org_id;

            END IF;


            -- ========================================================
            -- 9A. GLOBAL ADMIN
            --
            -- ADMIN is special: our architecture permits only the
            -- DRUTHION_PLATFORM anchor.
            -- ========================================================

            IF EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
                  AND r.organization_id IS NULL
            )
            THEN

                IF NOT EXISTS (
                    SELECT 1
                    FROM admin.organization o
                    WHERE o.organization_id = v_org_id
                      AND o.organization_id = admin.fn_provider_organization_id()
                      AND o.parent_organization_id IS NULL
                      AND o.status = true
                )
                THEN

                    RAISE EXCEPTION
                        'Global ADMIN may only be anchored to DRUTHION_PLATFORM.';

                END IF;


                -- We intentionally do NOT create every ADMIN interface.
                -- If the user already has an ADMIN anchor, skip.
                --
                -- Creating new global administrators will later get its
                -- own dedicated platform-admin operation.

                IF EXISTS (
                    SELECT 1
                    FROM admin.user_role ur
                    WHERE ur.user_id = v_user_id
                      AND ur.role_id = p_role_id
                      AND ur.organization_id = v_org_id
                      AND ur.status = true
                )
                THEN
                    v_skipped_total := v_skipped_total + 1;
                    CONTINUE;
                END IF;


                RAISE EXCEPTION
                    'New global ADMIN anchors must be created through the dedicated Platform Administrator workflow.';

            END IF;


            -- ========================================================
            -- 9B. ORDINARY ROLE
            --
            -- Only materialize interfaces satisfying ALL:
            --
            -- role grant
            -- + active interface/module/application
            -- + provisioned application
            -- + role_application
            -- + complete Step 7J invariant
            -- ========================================================

            INSERT INTO admin.user_role (
                user_id,
                role_id,
                organization_id,
                application_id,
                module_id,
                interface_id,
                status,
                assigned_by
            )

            SELECT
                v_user_id,
                p_role_id,
                v_org_id,
                ai.application_id,
                ai.module_id,
                ai.interface_id,
                true,
                v_caller_id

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
              ON oa.organization_id = v_org_id
             AND oa.application_id = ai.application_id
             AND oa.status = true

            JOIN admin.role_application ra
              ON ra.role_id = p_role_id
             AND ra.application_id = ai.application_id
             AND ra.status = true

            WHERE rip.role_id = p_role_id
              AND rip.status = true
              AND rip.effect = 'ALLOW'

              AND admin.fn_is_valid_user_role_assignment(
                  v_user_id,
                  p_role_id,
                  v_org_id,
                  ai.application_id,
                  ai.module_id,
                  ai.interface_id
              )

              AND NOT EXISTS (
                  SELECT 1

                  FROM admin.user_role existing

                  WHERE existing.user_id = v_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;

            v_created_total :=
                v_created_total + v_row_count;


            -- --------------------------------------------------------
            -- Count valid role interfaces already assigned.
            -- This is informational only.
            -- --------------------------------------------------------

            SELECT count(*)
            INTO v_row_count

            FROM admin.role_interface_privilege rip

            JOIN admin.application_interface ai
              ON ai.interface_id = rip.interface_id
             AND ai.status = true

            JOIN admin.organization_application oa
              ON oa.organization_id = v_org_id
             AND oa.application_id = ai.application_id
             AND oa.status = true

            JOIN admin.role_application ra
              ON ra.role_id = p_role_id
             AND ra.application_id = ai.application_id
             AND ra.status = true

            WHERE rip.role_id = p_role_id
              AND rip.status = true
              AND rip.effect = 'ALLOW'

              AND EXISTS (
                  SELECT 1

                  FROM admin.user_role existing

                  WHERE existing.user_id = v_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            v_skipped_total :=
                v_skipped_total
                + greatest(
                    v_row_count - v_created_total,
                    0
                );

        END LOOP;

    END LOOP;


    -- ================================================================
    -- 10. RESULT
    -- ================================================================

    RETURN jsonb_build_object(
        'role_id',
        p_role_id,

        'users_processed',
        array_length(p_user_ids, 1),

        'organizations_processed',
        array_length(p_organization_ids, 1),

        'rows_created',
        v_created_total,

        'rows_skipped_existing',
        v_skipped_total
    );

END;
$$;

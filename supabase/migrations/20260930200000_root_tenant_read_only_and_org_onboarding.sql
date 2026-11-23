-- ============================================================================
-- ROOT tenant read-only enforcement, and atomic organization onboarding
--
-- Two changes, deliberately in one migration because the second depends on the first:
--
-- PART A -- System Administrator (ROOT) stops getting implicit CREATE/UPDATE/DELETE authority
--   in every organization it can enter. Before this migration, admin.fn_is_confirmed_administrator_in_org
--   returned true for ANY active organization, and five call sites treated that as "and therefore
--   full write authority" as well as "and therefore may view/enter" -- two different questions
--   answered by the same boolean. ROOT switched into a customer organization could create/edit/
--   delete tenant roles, assign access, and manage app users there, purely by being ROOT -- not
--   because it held any real grant in that organization.
--
--   The fix is NOT to change fn_is_confirmed_administrator_in_org (it is also the "may switch
--   into / may view" gate for fn_switch_organization, fn_switch_application and
--   fn_all_active_interfaces_as_grants' outer visibility check -- ROOT must keep the ability to
--   enter and READ any active organization). Instead:
--     1. admin.fn_effective_interface_privileges' Platform Root arm (arm 3) now grants full CRUD
--        only in ROOT's own home organization (admin.fn_provider_organization_id()) and READ
--        everywhere else it can enter.
--     2. The five "can manage" oracles that OR'd an unconditional fn_is_confirmed_administrator_in_org
--        bypass around their own real-privilege fallback check now rely on that fallback alone
--        (fn_can_access_organization + fn_has_interface_privilege_in_org), which -- because of (1)
--        -- now correctly resolves to "yes, everywhere in the home org; no, elsewhere, unless ROOT
--        also holds a real explicit grant there". Removing a redundant bypass rather than adding a
--        new one keeps this the smaller diff.
--     3. Two of those five (fn_can_manage_user_organization, fn_assign_access) get one narrow,
--        additional carve-out: a brand-new organization that holds no active role assignment yet
--        may still have its first Organization Administrator created and assigned by ROOT. This
--        is what PART B's onboarding needs, and it self-closes the instant that first assignment
--        succeeds (admin.fn_organization_has_no_role_holders then becomes false for that org,
--        permanently, until every role holder is later removed by someone who was actually
--        authorized to).
--
--   fn_remove_access already required the caller to hold a real, active user_role row in the
--   target organization (not a ROOT bypass) -- already correct, left untouched.
--   fn_can_view_role / fn_can_view_role_row / fn_can_view_app_user were never gated by the
--   restricted oracle either -- ROOT keeps read visibility into every organization it can enter,
--   matching "ROOT may inspect permitted organization registration and summary information."
--
-- PART B -- admin.fn_onboard_organization: one transactional RPC behind the new two-step
--   "Create Organization" wizard. It delegates organization creation (and ORG_ADMIN template
--   enablement) to the existing, unmodified admin.fn_provision_organization, then creates the
--   first Organization Administrator's app_user profile, organization membership, and role
--   materialization in the SAME transaction -- so a failure at any point (including the bootstrap
--   carve-out from PART A being what allows the role materialization step to succeed) rolls the
--   organization back too. It never creates or touches a Supabase Auth identity itself: the
--   caller (the onboard-organization Edge Function) mints that first, exactly like
--   create-app-user does for an ordinary App User, and is responsible for deleting it if this RPC
--   raises.
-- ============================================================================


-- ----------------------------------------------------------------------------
-- PART A.0 -- new predicate: does this organization have anyone with an active role yet.
-- ----------------------------------------------------------------------------
create or replace function admin.fn_organization_has_no_role_holders(p_organization_id bigint)
returns boolean
language sql stable security definer
set search_path = admin, pg_temp
as $$
  select p_organization_id is not null
    and not exists (
      select 1 from admin.user_role ur
      where ur.organization_id = p_organization_id and ur.status = true
    );
$$;

alter function admin.fn_organization_has_no_role_holders(bigint) owner to postgres;
revoke all on function admin.fn_organization_has_no_role_holders(bigint) from public;
grant execute on function admin.fn_organization_has_no_role_holders(bigint) to authenticated;


-- ----------------------------------------------------------------------------
-- PART A.1 -- fn_effective_interface_privileges: arm 3 (Platform Root) restricted to full CRUD
-- in the home organization only; READ is unaffected everywhere else ROOT can enter.
-- ----------------------------------------------------------------------------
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
    -- arm 3 -- Platform Root implicit expansion. Full CRUD only in ROOT's own home
    -- organization (admin.fn_provider_organization_id()); READ only everywhere else --
    -- ⚠️ 20260930200000: Root may inspect any active organization it can enter but must
    --    not implicitly write inside a tenant it does not operationally own, "just
    --    because it created it" or because it is ROOT. See this migration's header.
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
      and (
        cp.privilege_code = 'READ'
        or p_organization_id = admin.fn_provider_organization_id()
      )
  )
  select distinct e.interface_id, e.privilege_id
  from effective e;
$$;


-- ----------------------------------------------------------------------------
-- PART A.2 -- fn_all_active_interfaces_as_grants: same restriction, for the frontend's own
-- "does ROOT get an implicit grant tree here" read (getGrantedApplications). The outer
-- fn_is_confirmed_administrator_in_org(p_organization_id) gate is UNCHANGED -- it is "which
-- organizations can ROOT see something in", not "which organizations can ROOT write in", and
-- stays permissive (any active organization). Only the privilege set returned for a non-home
-- organization narrows to READ.
-- ----------------------------------------------------------------------------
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
    and admin.fn_is_confirmed_administrator_in_org(p_organization_id)
    and (
      cp.privilege_code = 'READ'
      or p_organization_id = admin.fn_provider_organization_id()
    );
$$;


-- ----------------------------------------------------------------------------
-- PART A.3 -- fn_can_create_role: the unconditional "_in_org" bypass in the organization-scoped
-- branch is removed. The real-privilege fallback (fn_can_access_organization AND
-- fn_has_interface_privilege_in_org(..., 'CREATE')) is what decides now, for ROOT same as anyone
-- -- which, after A.1, is true in ROOT's home organization and false elsewhere unless ROOT holds
-- a real CREATE grant there. The p_organization_id IS NULL branch (creating a GLOBAL role, always
-- ROOT-only) is untouched.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION "admin"."fn_can_create_role"("p_organization_id" bigint, "p_application_id" bigint) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    case
      when p_organization_id is null then admin.fn_is_confirmed_administrator()
      else
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['ROLES'], 'CREATE')
        and exists (select 1 from admin.application a where a.application_id = p_application_id and a.status = true)
        and exists (select 1 from admin.organization_application oa where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true)
    end;
$$;


-- ----------------------------------------------------------------------------
-- PART A.4 -- fn_can_manage_role: same removal, for UPDATE/DELETE (role_update/role_delete RLS).
-- The organization_id IS NULL branch (global roles, ROOT-only) is untouched.
-- ----------------------------------------------------------------------------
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
          and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLES'], upper(p_privilege_code))
        )
      )
  );
$$;


-- ----------------------------------------------------------------------------
-- PART A.5 -- fn_can_manage_role_interface_privilege: same removal (fn_save_role_grants' own
-- UPDATE-permission check). The organization_id IS NULL branch is untouched.
-- ----------------------------------------------------------------------------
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
          and admin.fn_has_interface_privilege_in_org(r.organization_id, array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], upper(p_privilege_code))
        )
      )
  );
$$;


-- ----------------------------------------------------------------------------
-- PART A.6 -- fn_can_manage_user_organization: the unconditional bypass is replaced by the same
-- real-privilege fallback PLUS the bootstrap carve-out -- CREATE only, and only while the target
-- organization has no active role holder yet (i.e. it was just created and has no administrator).
-- This is the ONE place App User creation authority is decided for a brand-new organization; once
-- its first Organization Administrator is assigned, this carve-out never applies to it again.
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION "admin"."fn_can_manage_user_organization"("p_organization_id" bigint, "p_privilege_code" "text") RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    p_organization_id is not null
    and (
      (
        upper(p_privilege_code) = 'CREATE'
        and admin.fn_is_confirmed_administrator()
        and admin.fn_organization_has_no_role_holders(p_organization_id)
      )
      or (
        admin.fn_can_access_organization(p_organization_id)
        and admin.fn_has_interface_privilege_in_org(p_organization_id, array['APP_USERS', 'ACCESS_CONTROL'], upper(p_privilege_code))
      )
    );
$$;


-- ----------------------------------------------------------------------------
-- PART A.7 -- fn_assign_access: the per-organization "Caller must administer THIS organization"
-- check drops its unconditional fn_is_confirmed_administrator() bypass, replaced by the same real
-- fallback and the same bootstrap carve-out as A.6 (an organization with no role holder yet may
-- still receive its first one from ROOT). Every other rule in this function -- user/organization
-- validation, the ADMIN-role special case, the materialization JOIN and its dedupe -- is
-- untouched, copied verbatim.
-- ----------------------------------------------------------------------------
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
        --
        -- ⚠️ 20260930200000: NO MORE UNCONDITIONAL fn_is_confirmed_administrator() BYPASS.
        --    A confirmed administrator now needs a REAL grant here (arm 3 of
        --    fn_effective_interface_privileges only supplies CREATE in ROOT's own home
        --    organization) -- except the one-time bootstrap carve-out: an organization that
        --    holds no active role assignment yet may still receive its first one from ROOT.
        -- ------------------------------------------------------------

        IF NOT (
            (
                admin.fn_is_confirmed_administrator()
                AND admin.fn_organization_has_no_role_holders(v_org_id)
            )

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


-- ----------------------------------------------------------------------------
-- PART B -- fn_onboard_organization: one transaction, organization through first-administrator
-- role materialization. Takes an ALREADY-MINTED Supabase Auth identity (p_admin_auth_user_id) --
-- the calling Edge Function creates it first with the administrator-entered password, exactly
-- like create-app-user's Layer 1, and must delete it if this call raises.
-- ----------------------------------------------------------------------------
-- Defensive: an earlier draft of this same migration, applied within this same change window,
-- had one fewer parameter (no p_admin_phone). Dropping the stale overload first keeps this
-- idempotent against that specific history without leaving two callable versions live.
DROP FUNCTION IF EXISTS "admin"."fn_onboard_organization"(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[], uuid, text, text, text, text);

CREATE OR REPLACE FUNCTION "admin"."fn_onboard_organization"(
    "p_parent_organization_id" bigint,
    "p_organization_code" "text",
    "p_organization_name" "text",
    "p_organization_type" "text" DEFAULT 'OPERATING_ENTITY'::"text",
    "p_country_id" bigint DEFAULT NULL::bigint,
    "p_state_id" bigint DEFAULT NULL::bigint,
    "p_city_id" bigint DEFAULT NULL::bigint,
    "p_time_zone" "text" DEFAULT NULL::"text",
    "p_currency_code" "text" DEFAULT NULL::"text",
    "p_currency_symbol" "text" DEFAULT NULL::"text",
    "p_application_ids" bigint[] DEFAULT '{}'::bigint[],
    "p_admin_auth_user_id" "uuid" DEFAULT NULL::"uuid",
    "p_admin_email" "text" DEFAULT NULL::"text",
    "p_admin_display_name" "text" DEFAULT NULL::"text",
    "p_admin_first_name" "text" DEFAULT NULL::"text",
    "p_admin_last_name" "text" DEFAULT NULL::"text",
    "p_admin_phone" "text" DEFAULT NULL::"text"
) RETURNS "jsonb"
    LANGUAGE "plpgsql" SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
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
BEGIN
    -- ══ 1. CALLER, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═══════════════
    v_actor_id := admin.fn_caller_user_id();
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'No active app user found for the current session.';
    END IF;

    -- ══ 2. THE LOGIN IDENTITY MUST ALREADY EXIST ═════════════════════════════
    -- Postgres cannot create a Supabase Auth user; the calling Edge Function must have done
    -- that already, exactly as admin.fn_create_app_user_profile requires.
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
    -- Layer 1 (the Edge Function) has already minted an Auth user by this point -- saying so
    -- clearly here is what lets it report the real outcome and delete that orphaned identity.
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE lower(email) = v_email) THEN
        RAISE EXCEPTION 'An app user with the email % already exists.', v_email;
    END IF;
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE auth_user_id = p_admin_auth_user_id) THEN
        RAISE EXCEPTION 'That login identity is already linked to an app user.';
    END IF;

    -- ══ 4. THE ORGANIZATION ═══════════════════════════════════════════════
    -- Delegates authorization (fn_can_create_organization -- parent-from-context, never a
    -- browser-forged id, ROOT anchored to the provider, an Organization Administrator to its own
    -- active organization), creation (fn_provider_create_organization /
    -- fn_create_descendant_organization), requested-application entitlement bounded by the
    -- parent's own ceiling, and ORG_ADMIN template enablement (organization_role +
    -- role_application) to the exact same routine "New Organization" already uses, unmodified.
    -- Being inside THIS function's transaction is what makes a failure below roll it back too.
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
    -- ⚠️ SAME SHAPE AS fn_create_app_user_profile, INLINED RATHER THAN CALLED. That routine
    --    authorizes itself through fn_can_manage_user_organization -- correct for its own
    --    general-purpose callers, but re-deriving authority from an organization that, from
    --    every other caller's perspective, has existed for microseconds would make this
    --    operation's authorization story two checks instead of one. fn_can_create_organization
    --    above is the only authorization decision this operation makes.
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
    INSERT INTO admin.user_organization (user_id, organization_id, status, is_primary)
    VALUES (v_new_user_id, v_new_org_id, true, true);

    -- ══ 7. ORG_ADMIN, THROUGH THE EXISTING ROUTINE ═══════════════════════════
    -- fn_assign_access owns every rule about what may be assigned and materializes the
    -- user_role interface rows; none of that is reimplemented here. Its own per-organization
    -- authorization now (PART A.7) allows exactly this: a confirmed administrator, and an
    -- organization that -- one statement ago -- had no role holder yet.
    v_assigned := admin.fn_assign_access(ARRAY[v_new_user_id], ARRAY[v_new_org_id], v_org_admin_role);

    -- ══ 8. AUDIT ══════════════════════════════════════════════════════════
    INSERT INTO admin.access_change_audit
        (action, actor_user_id, target_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
    VALUES
        ('ASSIGN', v_actor_id, v_new_user_id, v_new_org_id, v_org_admin_role,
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
$$;

ALTER FUNCTION "admin"."fn_onboard_organization"(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[], uuid, text, text, text, text, text) OWNER TO "postgres";
REVOKE ALL ON FUNCTION "admin"."fn_onboard_organization"(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[], uuid, text, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION "admin"."fn_onboard_organization"(bigint, text, text, text, bigint, bigint, bigint, text, text, text, bigint[], uuid, text, text, text, text, text) TO "authenticated";

-- Rollback for 20260930230000_auth_uuid_identity_core.sql (revised in Backend Phase 1.1).
--
-- WHAT THIS REVERSES -- ONLY objects that 20260930230000 introduces or replaces:
--   * restores the 25 functions the migration replaces, to their LIVE pre-migration bodies;
--   * drops the 6 functions the migration introduces (admin.fn_auth_user_is_active, the (uuid) overloads
--     of admin.fn_user_holds_admin_role and admin.fn_effective_interface_privileges,
--     admin.fn_legacy_user_id_for, admin.fn_sync_employee_auth_user_id, admin.fn_assert_identity_pair);
--   * drops trigger trg_app_user_auth_user_id_sync and the three trg_assert_identity_pair triggers;
--   * drops the columns and indexes the migration adds (see STEP 4).
--
-- WHAT THIS DOES NOT TOUCH -- no legacy data is dropped, changed or nulled:
--   * every legacy numeric column (user_role.user_id / assigned_by, user_organization.user_id,
--     user_context.user_id, access_change_audit.actor_user_id / target_user_id, wfo_employee.app_user_id,
--     user_creation_request.*_user_id) and every row in admin.app_user;
--   * admin.app_user.auth_user_id and its unique index uq_app_user_auth_user_id_not_null -- both existed
--     BEFORE this migration (the migration only restates the index with IF NOT EXISTS), so they are not ours
--     to drop;
--   * the Supabase migration ledger (supabase_migrations.schema_migrations).
--
-- WHERE THE RESTORED DEFINITIONS COME FROM. Not from repository history alone: the CLI ledger for this
-- project lists 19 versions ending 20260924053628 while the live schema contains objects from migrations
-- through 20260930220000, so the ledger (and therefore "the repo's last CREATE OR REPLACE") cannot be
-- trusted to describe what is live. Every body below was captured from the live DruthionOne database on
-- 2026-09-24 (read-only) and is asserted equal to its live md5 -- see
-- supabase/audits/live_function_snapshot_20260930230000_2026-09-24.sql (the six functions named in the
-- Phase 1.1 brief in full; Appendix A for the rest). 22 of the 25 bodies are byte-identical to the last
-- repository definition; for 3 the repository text HAD DRIFTED from live and the live text is used:
-- fn_caller_organization_id, fn_grant_application_admin_access_core, fn_sync_role_holders.
--
-- DEFECTS FIXED IN THIS FILE relative to the 864-line rollback it replaces:
--   1. It restored fn_grant_application_admin_access_core with an INSERT naming access_change_audit.
--      actor_auth_user_id and then DROPPED that column, leaving the function failing at runtime. (Cause: the
--      repository's 20260930220000 was edited after it was applied to reference a column that only exists
--      after this migration. The live body has no such reference and is what is restored here.)
--   2. It restored fn_assign_access to the 20260926120000 body. Live is the much longer 20260930200000 body
--      (role_application / organization_role entitlement checks, the global-ADMIN anchor rule,
--      fn_organization_has_no_role_holders, fn_is_valid_user_role_assignment). Restoring the older text would
--      have silently DROPPED that validation.
--   3. It restored fn_caller_organization_id to the 20260910100000 body (SECURITY DEFINER, home organization
--      only). Live is SECURITY INVOKER and COALESCEs user_context.active_organization_id -- restoring the old
--      body would have made it ignore the active organization for every caller who had switched organization.
--   4. It deliberately left fn_can_access_organization and fn_authorized_organizations un-restored
--      ("pre-migration bodies are not recoverable"). They are recoverable from live and are restored here.
--   5. It asserted the migration was not applied "via supabase migration list". That evidence is unreliable
--      here; the drift guard below checks the live function bodies instead.
--   6. It did not cover the functions the Phase 1.1 closure adds to the migration (PART F).
--
-- IRREVERSIBLE LIMITATIONS -- read before relying on this file:
--   L1. DATA IN DROPPED COLUMNS IS LOST. Dropping the new columns discards their contents:
--       user_role.auth_user_id / assigned_by_auth_user_id, user_organization.auth_user_id,
--       user_context.auth_user_id, access_change_audit.actor_auth_user_id / target_auth_user_id,
--       user_creation_request.{requested_by,approved_by,rejected_by,provisioned_by,manager}_auth_user_id,
--       wfo_employee.auth_user_id. Nothing is orphaned: every legacy column is still populated, and each
--       uuid can be recomputed from admin.app_user (user_id -> auth_user_id) for any row whose legacy id is
--       set. Two exceptions are NOT recomputable: audit stamps for an actor or target with no
--       admin.app_user row, and wfo_employee.auth_user_id for an employee whose app_user_id is null. Neither
--       arises from a login that holds a role today, but they are stated, not assumed away.
--   L2. THE ACL HARDENING OF fn_grant_application_admin_access_core IS KEPT, ON PURPOSE. Live it had PUBLIC
--       EXECUTE and no caller check. Restoring its pre-migration body (which has no caller check) is safe only
--       because EXECUTE stays revoked from every client role; its legitimate callers are SECURITY DEFINER
--       functions owned by postgres. Re-granting PUBLIC EXECUTE here would knowingly reopen the hole.
--   L3. THE DRIFT GUARD MAY REFUSE. If any of the 25 functions has been changed (by anyone) since this
--       migration, STEP 0 aborts and names it. Restoring a captured body over a newer definition would silently
--       destroy that change. Resolve the drift, then re-run.
--   L4. EXECUTE PRIVILEGES OF THE RESTORED FUNCTIONS ARE WHATEVER THEY ARE NOW. CREATE OR REPLACE keeps the
--       existing ACL, and this migration does not alter the ACL of any function it replaces (except L2).
--   L5. fn_authorized_organizations is restored LF-normalised (live stores CRLF inside the body). Whitespace
--       only; the drift guard and the post-conditions compare CR-stripped md5s.
--   L6. RLS POLICIES, VIEWS AND EVERY LIVE FUNCTION NOT LISTED ABOVE ARE UNTOUCHED by both the migration and
--       this rollback. This file cannot, and does not claim to, restore anything outside that list.
--   L7. ROWS WRITTEN WHILE THE MIGRATION WAS APPLIED carry both id columns; after this rollback they keep their
--       legacy ids and lose the uuid copy (L1). The restored pre-migration functions never read the uuid copy.
--
-- Safe to run against a database where the migration was never applied: STEP 0 sees pre-migration bodies and
-- passes; every DROP is IF EXISTS; STEP 2 re-asserts the same bodies.

begin;

-- ============================================================================================
-- STEP 0: DRIFT GUARD. For each function: current body must equal the post-migration body (the migration is
-- applied) or the captured pre-migration body (already restored / never applied). Anything else has been
-- changed since, and restoring the old text would overwrite that change.
-- ============================================================================================
do $$
declare
  r record;
  v_cur text;
begin
  for r in
    select * from (values
      ('admin.fn_approve_user_creation_request(bigint)', 'c281a6819c4860ee901759af35b02591', 'aab62c0cf3993c032a4dcf6a90c921c9'),
      ('admin.fn_assign_access(bigint[],bigint[],bigint)', '26cc0d0814b2b175140b042ac8393c04', '9598e37f7642dcc727d4b7baf359a1fd'),
      ('admin.fn_authorized_organizations()', '1329730aa5b5dd80b4dbbdc4949efafd', '937e924239dd9da0bd536a5e82cad299'),
      ('admin.fn_caller_organization_id()', 'a97d0e2c7c011d7ac022fed922865d64', '3c806dd607264a10c8afc282dcf99601'),
      ('admin.fn_can_access_organization(bigint)', 'ae5cecac229b051dbcf653d70d90dd12', 'aca8fea19e95bebeec48c5211c50e50b'),
      ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])', 'a5a9dfdd7ad3d60294f4d2f0e9b2d29c', '23a5e80a051b6159ca31e8e66104d604'),
      ('admin.fn_create_app_user_profile(uuid,bigint,text,text,text,text,bigint)', 'c2f657c17f7b22a1c53bce1f1422f251', 'ad32637a1dee49fcbddc7c0a14ff208f'),
      ('admin.fn_current_user_role_codes()', '6f88b5794252ee8b82cb2f36484939a8', '435a50d1895c9b2ec27976b7307622f7'),
      ('admin.fn_grant_application_admin_access_core(bigint,bigint)', '5a3087629005f0aa8398f6c77a556543', '772f76949525767e4b71b5cbab456428'),
      ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)', 'bf66c37902a1f59d564cf8778c4afe6d', '0fff2ffea9ea2abd03ab9b4410497f85'),
      ('admin.fn_is_confirmed_administrator()', 'e796a7fa0aea65f9f875949cdebca85b', 'c6dfa3a7186c2b64d37ae52be02ce0cc'),
      ('admin.fn_may_impersonate_in_org(bigint,bigint)', '0a3f8de6fafdc82a43e3516ecc0dc778', 'f2e42ffdb67951623c445782b61debf4'),
      ('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)', '70c99aae6e74636213f5a054e6150460', 'ad711b386070268f42a460c429107ffd'),
      ('admin.fn_provision_app_user_from_request(bigint)', '15073f9d039d0d49c1e464f2bf8dc549', 'c37b72ef3689bcbb0e88aa57fd8365a3'),
      ('admin.fn_reject_user_creation_request(bigint,text)', '2056f61b2d0cd9f77fd09e507a40c0ea', '583e323b72c7113e15603a70c4c73f79'),
      ('admin.fn_remove_access(bigint,bigint,bigint)', '1d1405f94c81528e99422af8af238a0d', '73d6ed90f1aceb22a00bc09b9d6235f5'),
      ('admin.fn_set_user_organization_membership_status(bigint,bigint,boolean)', '0270cb0387a1ec641737e639f49a9cd8', 'e60516eae32ec9d54345b1994ce21138'),
      ('admin.fn_submit_user_creation_request(bigint,bigint,bigint,text,text,text,text,text,text,text,bigint,date,uuid)', '97ac28966726f8a8e6acfe1e9409be99', '92263f5743af240519a3b64f376bbb76'),
      ('admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb)', '0d01544fb7f7d6217a1ac65d4ce406b5', 'ee1689d512dc8c2a8225c49d87822536'),
      ('admin.fn_switch_application(bigint)', '28eef609b52a35385b1411107a40fd30', 'ee4c574e993d06a621aff6773d4be5d1'),
      ('admin.fn_switch_organization(bigint)', '6ae148e9deb23b87fc8c0642dfc824ef', '24320eee4fc864a2af8d9cfa08fb0778'),
      ('admin.fn_sync_role_holders(bigint)', '94327bef39709302532944a5563d5e16', 'ac11fb4fcf6f9f43e842c8ee045060a4'),
      ('wfo.fn_current_employee_id()', '22f0918a8d8eff185ee7731a542aa23a', '685cc68c2517d11a77eebef9a1683dbd'),
      ('wfo.fn_hire_employee(jsonb)', '1616cdc3443de4c1f76ff465f0aff62f', 'cc1d41d3532c320b9220b8fda08eb79b'),
      ('wfo.fn_link_employee_login(uuid,bigint)', '78499a12a84532f532db9ab7f0e1adc8', 'a3cc6702536ae8feb3e55fb2508c3875')
    ) as v(fn, post_md5, pre_md5)
  loop
    select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure(r.fn);
    if v_cur is null then
      raise exception 'Rollback guard: % does not exist.', r.fn;
    end if;
    if v_cur <> r.post_md5 and v_cur <> r.pre_md5 then
      raise exception 'Rollback guard: % has been changed since 20260930230000 (current md5 %; expected % after the migration or % before it). Restoring the captured pre-migration body would overwrite that newer change. Review the drift first.', r.fn, v_cur, r.post_md5, r.pre_md5;
    end if;
  end loop;
end $$;

-- ============================================================================================
-- STEP 1: DROP THE TRIGGERS THE MIGRATION ADDED (first, so nothing fires while functions are swapped).
-- ============================================================================================
drop trigger if exists trg_app_user_auth_user_id_sync on admin.app_user;
drop trigger if exists trg_assert_identity_pair on admin.user_role;
drop trigger if exists trg_assert_identity_pair on admin.user_organization;
drop trigger if exists trg_assert_identity_pair on admin.user_context;

-- ============================================================================================
-- STEP 2: RESTORE THE 25 REPLACED FUNCTIONS TO THEIR LIVE PRE-MIGRATION BODIES. Same signatures as the
-- migration's versions, so CREATE OR REPLACE reuses each existing object and keeps its ACL (L4).
-- ============================================================================================

-- admin.fn_approve_user_creation_request  <- repo 20260926160000_restore_user_creation_request_functions.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_approve_user_creation_request(p_request_id bigint)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may approve user creation requests.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Submitted' then
    raise exception 'Only a Submitted request can be approved (this one is %).', v_row.status;
  end if;

  update admin.user_creation_request
  set status = 'Approved', approved_by_user_id = v_caller_user_id, approved_at = now()
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$function$;

-- admin.fn_assign_access  <- repo 20260930200000_root_tenant_read_only_and_org_onboarding.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_assign_access(p_user_ids bigint[], p_organization_ids bigint[], p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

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
$function$;

-- admin.fn_authorized_organizations  <- repo 20260927200200_authorized_organization_scope.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_authorized_organizations()
 RETURNS TABLE(organization_id bigint, parent_organization_id bigint, organization_code character varying, organization_name character varying, status boolean, depth integer, scope_source text, anchor_organization_id bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  with recursive

  caller as (
    select admin.fn_caller_user_id() as user_id
  ),

  -- ── ARM 1 -- PROVIDER ──────────────────────────────────────────────────────
  -- A confirmed Platform Root administrator inspects the COMPLETE hierarchy, including
  -- inactive organizations, because Organization Hub must be able to see and reactivate
  -- a deactivated branch.
  --
  -- ⚠️ CONFIRMED-ADMINISTRATOR SEMANTICS ARE WHATEVER THE LIVE CHAIN SAYS. This calls
  --    admin.fn_is_confirmed_administrator() and does not restate its rules. In
  --    particular it is NOT "member of the provider organization": that function requires
  --    an ADMIN role with role.organization_id IS NULL, held IN the provider
  --    organization. Plain staff membership grants nothing here.
  --
  -- ⚠️ THIS ARM IS CONTROL-PLANE VISIBILITY ONLY. It does not widen
  --    fn_can_access_organization and confers no business-data access.
  provider_scope as (
    select o.organization_id             as organization_id,
           o.parent_organization_id      as parent_organization_id,
           o.organization_code           as organization_code,
           o.organization_name           as organization_name,
           o.status                      as status,
           0                             as depth,
           'PROVIDER'::text              as scope_source,
           null::bigint                  as anchor_organization_id
    from admin.organization o
    where coalesce(admin.fn_is_confirmed_administrator(), false)
  ),

  -- ── ANCHOR CANDIDATES ──────────────────────────────────────────────────────
  -- ⚠️ ONLY ORGANIZATIONS THE CALLER ALREADY HAS AN EXPLICIT, ACTIVE ROW IN. This set
  --    bounds every call to the privilege oracle, and that bound is what keeps the design
  --    acyclic. It is deliberately small: the caller's own memberships and role
  --    assignments, deduplicated (admin.user_organization carries no uniqueness on
  --    (user_id, organization_id), so duplicates are real and must be collapsed).
  candidates as (
    select distinct uo.organization_id as organization_id
    from admin.user_organization uo
    join caller c on c.user_id = uo.user_id
    where uo.status = true
      and uo.organization_id is not null
    union
    select distinct ur.organization_id
    from admin.user_role ur
    join caller c on c.user_id = ur.user_id
    where ur.status = true
      and ur.organization_id is not null
  ),

  -- The candidate must be a real, ACTIVE organization.
  -- ⚠️ ACTIVE IS REQUIRED ON THE TENANT SIDE, MATCHING fn_can_access_organization, which
  --    begins `o.status = true`. A deactivated organization is not administrable by its
  --    own members; only the provider arm sees it.
  candidate_orgs as (
    select o.organization_id as organization_id
    from candidates cd
    join admin.organization o on o.organization_id = cd.organization_id
    where o.status = true
  ),

  -- ── ANCHOR TEST -- the ONLY place the privilege oracle is called ──────────
  -- Exactly one evaluation per candidate. Never inside the walk below.
  anchors as (
    select co.organization_id as organization_id
    from candidate_orgs co
    where admin.fn_has_interface_privilege_in_org(
            co.organization_id, array['ORGANIZATIONS'], 'READ')
  ),

  -- ── ARMS 2 and 3 -- ADMIN_ANCHOR + SUBTREE, by structural descent ─────────
  -- ⚠️ CYCLE SAFETY IS PATH-BASED, NOT DEPTH-BASED. The live write path has no cycle
  --    protection (trg_protect_organization_hierarchy blocks only self-parenting), so a
  --    multi-node cycle A->B->C->A can already exist in this data. A `depth < n` ceiling
  --    alone would still walk the cycle n times and emit duplicate, wrong rows before
  --    stopping. Carrying the visited path and refusing to re-enter a node makes the walk
  --    terminate at the cycle's edge with correct rows. The depth ceiling is kept as a
  --    SECONDARY bound only.
  --
  -- ⚠️ AN INACTIVE NODE BLOCKS THE BRANCH -- it is not merely skipped. `child.status`
  --    is filtered in the RECURSIVE step, so an inactive B is never emitted AND never
  --    expanded, which is what stops an active C beneath it from being reached. Testing
  --    only the final descendant's status would have admitted C.
  walk as (
    select a.organization_id                 as organization_id,
           a.organization_id                 as anchor_organization_id,
           0                                 as depth,
           array[a.organization_id]          as visited
    from anchors a
    union all
    select child.organization_id,
           w.anchor_organization_id,
           w.depth + 1,
           array_append(w.visited, child.organization_id)
    from walk w
    join admin.organization child
      on child.parent_organization_id = w.organization_id
    where child.status = true
      and not (child.organization_id = any (w.visited))
      and w.depth < 32
  ),

  anchored_scope as (
    select o.organization_id        as organization_id,
           o.parent_organization_id as parent_organization_id,
           o.organization_code      as organization_code,
           o.organization_name      as organization_name,
           o.status                 as status,
           w.depth                  as depth,
           case when w.depth = 0 then 'ADMIN_ANCHOR'::text else 'SUBTREE'::text end as scope_source,
           w.anchor_organization_id as anchor_organization_id
    from walk w
    join admin.organization o on o.organization_id = w.organization_id
  ),

  -- ── ARM 4 -- MEMBERSHIP ───────────────────────────────────────────────────
  -- ⚠️ MEMBERSHIP MEANS admin.user_organization, NOT admin.user_role. A role assignment
  --    naming an organization makes that organization an anchor CANDIDATE, but it does
  --    not by itself authorize seeing the organization: the standing D2 rule is that
  --    user_role alone is not membership authorization. If the caller holds
  --    ORGANIZATIONS/READ there they get ADMIN_ANCHOR from the arm above; otherwise a
  --    bare role row yields nothing.
  --
  -- ⚠️ MEMBERSHIP NEVER PROPAGATES. Self only. anchor_organization_id is NULL because
  --    membership anchors nothing -- that NULL is the machine-readable statement that no
  --    subtree follows from this row.
  membership_scope as (
    select o.organization_id        as organization_id,
           o.parent_organization_id as parent_organization_id,
           o.organization_code      as organization_code,
           o.organization_name      as organization_name,
           o.status                 as status,
           0                        as depth,
           'MEMBERSHIP'::text       as scope_source,
           null::bigint             as anchor_organization_id
    from admin.user_organization uo
    join caller c on c.user_id = uo.user_id
    join admin.organization o on o.organization_id = uo.organization_id
    where uo.status = true
      and o.status = true
  ),

  combined as (
    select * from provider_scope
    union all
    select * from anchored_scope
    union all
    select * from membership_scope
  ),

  -- ── DEDUPLICATION -- exactly one row per organization, deterministically ──
  -- PROVIDER > ADMIN_ANCHOR > SUBTREE > MEMBERSHIP, then smallest depth, then smallest
  -- anchor, then organization_id. Total order, so the chosen row never varies between
  -- calls or plans.
  ranked as (
    select cb.*,
           row_number() over (
             partition by cb.organization_id
             order by case cb.scope_source
                        when 'PROVIDER'     then 1
                        when 'ADMIN_ANCHOR' then 2
                        when 'SUBTREE'      then 3
                        when 'MEMBERSHIP'   then 4
                        else 5
                      end,
                      cb.depth,
                      cb.anchor_organization_id nulls first,
                      cb.organization_id
           ) as rn
    from combined cb
  )

  select r.organization_id,
         r.parent_organization_id,
         r.organization_code,
         r.organization_name,
         r.status,
         r.depth,
         r.scope_source,
         r.anchor_organization_id
  from ranked r
  where r.rn = 1
  order by r.organization_id;
$function$;

-- admin.fn_caller_organization_id  <- live capture (repo text differs from live)
CREATE OR REPLACE FUNCTION admin.fn_caller_organization_id()
 RETURNS bigint
 LANGUAGE sql
 STABLE
 SET search_path TO 'admin', 'auth', 'pg_temp'
AS $function$
  SELECT COALESCE(uc.active_organization_id, au.organization_id)
  FROM admin.app_user AS au
  LEFT JOIN admin.user_context AS uc ON uc.user_id = au.user_id
  WHERE au.auth_user_id = auth.uid()
  LIMIT 1
$function$;

-- admin.fn_can_access_organization  <- repo 20260930210000_organization_lifecycle_status_and_deletion.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_can_access_organization(p_organization_id bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

    SELECT
        p_organization_id IS NOT NULL

        AND EXISTS (
            SELECT 1
            FROM admin.organization o
            WHERE o.organization_id = p_organization_id
        )

        AND (

            -- Platform Root / global ADMIN: any EXISTING organization, active or
            -- not -- management and reactivation must not require the thing being
            -- reactivated to already be active.
            admin.fn_is_confirmed_administrator()

            OR

            -- Explicit membership: requires EFFECTIVE status now, not merely the
            -- organization's own row.
            (
                admin.fn_is_organization_effectively_active(p_organization_id)

                AND EXISTS (
                    SELECT 1

                    FROM admin.user_organization uo

                    WHERE uo.user_id =
                        admin.fn_caller_user_id()

                      AND uo.organization_id =
                        p_organization_id

                      AND uo.status = true
                )
            )

            OR

            -- Direct-child oversight (see header note above).
            EXISTS (
                SELECT 1
                FROM admin.organization child
                JOIN admin.user_organization uo
                  ON uo.organization_id = child.parent_organization_id
                 AND uo.user_id = admin.fn_caller_user_id()
                 AND uo.status = true
                WHERE child.organization_id = p_organization_id
                  AND admin.fn_has_interface_privilege_in_org(
                        child.parent_organization_id, ARRAY['ORGANIZATIONS'], 'READ')
            )

        );

$function$;

-- admin.fn_complete_organization_onboarding  <- repo 20260927201000_onboarding_provision_before_role.sql (md5-identical to live)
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

  insert into admin.user_organization (user_id, organization_id, is_primary, status)
  values (v_user_id, v_org_id, true, true);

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

  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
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

-- admin.fn_create_app_user_profile  <- repo 20260929100300_create_app_user_profile.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_create_app_user_profile(p_auth_user_id uuid, p_organization_id bigint, p_email text, p_display_name text, p_first_name text DEFAULT NULL::text, p_last_name text DEFAULT NULL::text, p_role_id bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_actor_id   bigint;
  v_new_id     bigint;
  v_user_code  text;
  v_email      text := lower(btrim(p_email));
  v_assigned   jsonb := '{}'::jsonb;
begin
  -- ══ 1. THE ACTOR, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═════════════
  v_actor_id := admin.fn_caller_user_id();
  if v_actor_id is null then
    raise exception 'No active app user found for the current session. This routine must be called with the acting administrator''s token, not a service key.';
  end if;

  -- ══ 2. ARGUMENTS ═════════════════════════════════════════════════════════
  if p_auth_user_id is null then
    raise exception 'A login identity is required. The Auth user must be created before this routine is called.';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if v_email is null or v_email = '' then
    raise exception 'An email address is required.';
  end if;
  if p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'A display name is required.';
  end if;

  -- ══ 3. AUTHORIZE THE ACTOR IN THE TARGET ORGANIZATION ════════════════════
  -- The same oracle admin.app_user's own RLS insert policy uses, checked here so the refusal is
  -- a sentence rather than an opaque row-level-security violation.
  if not admin.fn_can_manage_user_organization(p_organization_id, 'CREATE') then
    raise exception 'You are not authorized to create app users in that organization.';
  end if;

  -- ══ 4. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
  -- ⚠️ LAYER 1 HAS ALREADY CREATED AN AUTH USER BY THIS POINT. Saying "that email is already in
  --    use" clearly here is what lets the Edge Function report the real outcome instead of
  --    leaving the caller to interpret a constraint violation.
  if exists (select 1 from admin.app_user where lower(email) = v_email) then
    raise exception 'An app user with the email % already exists.', v_email;
  end if;
  if exists (select 1 from admin.app_user where auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an app user.';
  end if;

  -- ══ 5. THE PROFILE ═══════════════════════════════════════════════════════
  -- ⚠️ user_code IS GENERATED HERE BECAUSE NOTHING ELSE GENERATES IT. Taking the sequence value
  --    first lets the code be derived from the id that is about to be used, in the USR000001
  --    format the existing seeded row already carries. user_id is an identity column declared
  --    BY DEFAULT, so supplying it explicitly is permitted.
  v_new_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
  v_user_code := 'USR' || lpad(v_new_id::text, 6, '0');

  insert into admin.app_user (
    user_id, user_code, auth_user_id, organization_id,
    email, display_name, first_name, last_name,
    status, account_state, created_by_user_id, activated_at
  )
  values (
    v_new_id, v_user_code, p_auth_user_id, p_organization_id,
    v_email, btrim(p_display_name), nullif(btrim(coalesce(p_first_name, '')), ''), nullif(btrim(coalesce(p_last_name, '')), ''),
    true, 'ACTIVE', v_actor_id, now()
  );

  -- ══ 6. MEMBERSHIP ════════════════════════════════════════════════════════
  -- ⚠️ REQUIRED BEFORE fn_assign_access WILL DO ANYTHING. That routine refuses an ordinary role
  --    for a user who is not an active member of the organization -- so a create path that
  --    skipped this could never assign a role, which is exactly today's behaviour.
  insert into admin.user_organization (user_id, organization_id, status, is_primary)
  values (v_new_id, p_organization_id, true, true);

  -- ══ 7. THE ROLE, THROUGH THE EXISTING ROUTINE ════════════════════════════
  -- Optional: a profile may legitimately be created before access is decided. When a role IS
  -- given, fn_assign_access owns every rule about what may be assigned and materializes the
  -- user_role interface rows -- none of which is reimplemented here.
  if p_role_id is not null then
    v_assigned := admin.fn_assign_access(array[v_new_id], array[p_organization_id], p_role_id);
  end if;

  return jsonb_build_object(
    'user_id',         v_new_id,
    'user_code',       v_user_code,
    'email',           v_email,
    'organization_id', p_organization_id,
    'role_id',         p_role_id,
    'access',          v_assigned
  );
end;
$function$;

-- admin.fn_current_user_role_codes  <- repo 20260911132000_current_user_role_codes.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_current_user_role_codes()
 RETURNS TABLE(application_id bigint, role_code text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select distinct r.application_id, r.role_code
  from admin.app_user u
  join admin.user_role ur on ur.user_id = u.user_id and ur.status = true
  join admin.role r on r.role_id = ur.role_id and r.status = true
  where u.auth_user_id = auth.uid() and u.status = true;
$function$;

-- admin.fn_grant_application_admin_access_core  <- live capture (repo text differs from live)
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
  v_caller_id bigint := admin.fn_caller_user_id();
begin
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
  join admin.app_user au on au.user_id = ur.user_id and au.status = true
  where ur.organization_id = p_organization_id and ur.status = true;

  if v_org_admin_ids is null or array_length(v_org_admin_ids, 1) is null then
    return jsonb_build_object('admin_role_id', v_role_id, 'org_admins_granted', 0, 'note', 'No active Organization Admin was found for this organization yet.');
  end if;

  -- admin.fn_assign_access owns every rule about what may be materialized (active membership,
  -- active provisioning, role_application, no duplicate rows) -- none of it is reimplemented here,
  -- and it is naturally idempotent: retrying this whole routine skips rows it already created.
  v_assign_result := admin.fn_assign_access(v_org_admin_ids, ARRAY[p_organization_id], v_role_id);

  insert into admin.access_change_audit
    (action, actor_user_id, target_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
  values
    ('ASSIGN', v_caller_id, null, p_organization_id, v_role_id, '{}', ARRAY[v_role_id], coalesce((v_assign_result ->> 'rows_created')::int, 0));

  return jsonb_build_object(
    'admin_role_id', v_role_id,
    'org_admins_granted', array_length(v_org_admin_ids, 1),
    'assign_result', v_assign_result
  );
end;
$function$;

-- admin.fn_has_interface_privilege_in_org  <- repo 20260906150000_access_control_workspace.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_has_interface_privilege_in_org(p_organization_id bigint, p_interface_codes text[], p_privilege_code text DEFAULT 'READ'::text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select exists (
    select 1
    from admin.app_user au
    join admin.fn_effective_interface_privileges(au.user_id, p_organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid()
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code
  );
$function$;

-- admin.fn_is_confirmed_administrator  <- repo 20260926120000_system_administrator_full_access.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_is_confirmed_administrator()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select admin.fn_user_holds_admin_role(admin.fn_caller_user_id());
$function$;

-- admin.fn_may_impersonate_in_org  <- repo 20260929100400_impersonation_role_gate.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_may_impersonate_in_org(p_user_id bigint, p_organization_id bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_org_admin_role bigint;
begin
  if p_user_id is null or p_organization_id is null then
    return false;
  end if;

  -- (a) Platform Root: the whole tree. fn_user_holds_admin_role already requires the global
  --     ADMIN role anchored at the provider, so this is not a name comparison.
  if admin.fn_user_holds_admin_role(p_user_id) then
    return exists (
      select 1 from admin.organization
      where organization_id = p_organization_id and status = true
    );
  end if;

  -- (b) ORG_ADMIN: their own subtree only.
  select role_id into v_org_admin_role
  from admin.role
  where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    return false;
  end if;

  -- The target organization must appear in the initiator's authorized scope, anchored at an
  -- organization where they actually hold ORG_ADMIN. `anchor_organization_id` is the
  -- organization the scope row was granted FROM, so requiring an active ORG_ADMIN user_role at
  -- that anchor is what confines this to a subtree they administer rather than merely one they
  -- can see.
  return exists (
    select 1
    from admin.fn_authorized_organizations() ao
    join admin.user_role ur
      on ur.user_id = p_user_id
     and ur.role_id = v_org_admin_role
     and ur.organization_id = ao.anchor_organization_id
     and ur.status = true
    where ao.organization_id = p_organization_id
      and ao.status = true
  );
end;
$function$;

-- admin.fn_onboard_organization  <- repo 20260930220000_application_provisioning_admin_grant.sql (md5-identical to live)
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
    INSERT INTO admin.user_organization (user_id, organization_id, status, is_primary)
    VALUES (v_new_user_id, v_new_org_id, true, true);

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
$function$;

-- admin.fn_provision_app_user_from_request  <- repo 20260930220000_application_provisioning_admin_grant.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_provision_app_user_from_request(p_request_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
  v_login_email text;
  v_new_user_id bigint;
  v_sequence text;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login_email := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));

  if exists (select 1 from admin.app_user where lower(email) = v_login_email) then
    raise exception 'An app user with this email already exists.';
  end if;

  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_new_user_id := nextval(v_sequence);

  insert into admin.app_user (user_id, organization_id, email, display_name, first_name, last_name, status, user_code)
  overriding system value
  values (v_new_user_id, v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true, 'USR' || lpad(v_new_user_id::text, 6, '0'));

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  -- ⚠️ 20260930220000: CLOSES THE EMPLOYEE-LOGIN LOOP. This request may have come from
  --    wfo.fn_request_employee_login (requesting_employee_id set), in which case the employee row
  --    wfo.fn_hire_employee already created still has app_user_id null -- this is the one and
  --    only place that back-fill happens, guarded by "still unlinked" so a request approved
  --    twice, or a race with a manual Link Existing Login, can never overwrite an existing link.
  if v_row.requesting_employee_id is not null then
    update wfo.wfo_employee
    set app_user_id = v_new_user_id
    where employee_id = v_row.requesting_employee_id
      and organization_id = v_row.requested_organization_id
      and app_user_id is null;
  end if;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$function$;

-- admin.fn_reject_user_creation_request  <- repo 20260926160000_restore_user_creation_request_functions.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may reject user creation requests.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'A rejection reason is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status not in ('Submitted', 'Approved') then
    raise exception 'Only a Submitted or Approved request can be rejected (this one is %).', v_row.status;
  end if;

  update admin.user_creation_request
  set status = 'Rejected', rejected_by_user_id = v_caller_user_id, rejection_reason = btrim(p_reason)
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$function$;

-- admin.fn_remove_access  <- repo 20260930180000_role_state_location_authorization_repair.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_remove_access(p_user_id bigint, p_organization_id bigint, p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_id bigint;
  v_previous_roles bigint[];
  v_resulting_roles bigint[];
  v_interface_ids bigint[];
  v_deactivated int := 0;
  v_audit_id bigint;
  v_is_admin_role boolean;
  v_remaining_admins int;
begin
  if p_user_id is null or p_organization_id is null or p_role_id is null then
    raise exception 'A user, an organization, and a role are all required.';
  end if;

  select user_id into v_caller_id
  from admin.app_user
  where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  -- Organization-scoped authority -- identical predicate to fn_assign_access.
  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ur.user_id = v_caller_id and ur.organization_id = p_organization_id and ur.status = true
      and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
  ) then
    raise exception 'You do not have permission to remove access in organization %.', p_organization_id
      using detail = jsonb_build_object('unauthorized_organization_id', p_organization_id)::text;
  end if;

  -- "Before" state, captured before anything is written.
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;

  if not (p_role_id = any(v_previous_roles)) then
    raise exception 'That user holds no active assignment for this role in this organization.'
      using detail = jsonb_build_object('user_id', p_user_id, 'organization_id', p_organization_id, 'role_id', p_role_id)::text;
  end if;

  -- Lock-out guard: the final active System Administrator must not be removable. There is no
  -- in-app path back from removing the last one; refusing here is cheaper than the operator-only
  -- SQL recovery procedure in supabase/RUNBOOK.md.
  select (r.role_code = 'ADMIN') into v_is_admin_role
  from admin.role r where r.role_id = p_role_id;

  if v_is_admin_role then
    select count(distinct ur.user_id) into v_remaining_admins
    from admin.user_role ur
    join admin.app_user au on au.user_id = ur.user_id and au.status = true
    where ur.organization_id = p_organization_id and ur.role_id = p_role_id and ur.status = true
      and ur.user_id <> p_user_id;

    if v_remaining_admins = 0 then
      raise exception 'Refusing to remove the last System Administrator in organization % -- no one would be able to grant it back.', p_organization_id
        using detail = jsonb_build_object('organization_id', p_organization_id, 'role_id', p_role_id)::text;
    end if;
  end if;

  -- Which interfaces this removal affects -- recorded for the receipt and the audit row.
  select coalesce(array_agg(distinct ur.interface_id), '{}') into v_interface_ids
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id
    and ur.role_id = p_role_id and ur.status = true;

  -- The removal itself: every matching row, one statement, one transaction.
  update admin.user_role
  set status = false, updated_at = now()
  where user_id = p_user_id and organization_id = p_organization_id
    and role_id = p_role_id and status = true;
  get diagnostics v_deactivated = row_count;

  -- "After" state.
  select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
  from admin.user_role ur
  where ur.user_id = p_user_id and ur.organization_id = p_organization_id and ur.status = true;

  insert into admin.access_change_audit
    (action, actor_user_id, target_user_id, organization_id, role_id,
     previous_role_ids, resulting_role_ids, interface_ids, rows_deactivated)
  values
    ('REMOVE', v_caller_id, p_user_id, p_organization_id, p_role_id,
     v_previous_roles, v_resulting_roles, v_interface_ids, v_deactivated)
  returning access_change_audit_id into v_audit_id;

  return jsonb_build_object(
    'ok', true,
    'action', 'REMOVE',
    'audit_reference', v_audit_id,
    'user_id', p_user_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'affected_table', 'user_role',
    'rows_deactivated', v_deactivated,
    'previous_role_ids', v_previous_roles,
    'resulting_role_ids', v_resulting_roles,
    'interface_ids', v_interface_ids,
    'completed_at', now()
  );
end;
$function$;

-- admin.fn_set_user_organization_membership_status  <- repo 20260927201600_d1_identity_request_integrity.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_set_user_organization_membership_status(p_user_id bigint, p_organization_id bigint, p_status boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_user_id is null or p_organization_id is null then raise exception 'User and organization are required.'; end if;
  if not admin.fn_can_manage_user_organization(p_organization_id, case when p_status then 'CREATE' else 'UPDATE' end) then
    raise exception 'You do not have permission to manage this organization membership.';
  end if;
  if not exists (select 1 from admin.app_user where user_id = p_user_id and status) then
    raise exception 'The selected app user is inactive or does not exist.';
  end if;
  if p_status then
    insert into admin.user_organization (user_id, organization_id, is_primary, status)
    values (p_user_id, p_organization_id, false, true)
    on conflict (user_id, organization_id) do update set status = true;
  else
    update admin.user_organization set status = false
    where user_id = p_user_id and organization_id = p_organization_id and status;
    -- A disabled organization cannot leave its cached roles active. This does not affect roles
    -- in the user's other organizations and therefore cannot globally disable a shared identity.
    update admin.user_role set status = false
    where user_id = p_user_id and organization_id = p_organization_id and status;
  end if;
end
$function$;

-- admin.fn_submit_user_creation_request  <- repo 20260930220000_application_provisioning_admin_grant.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_submit_user_creation_request(p_requested_organization_id bigint, p_requested_application_id bigint, p_requested_role_id bigint, p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_user_id bigint, p_requested_start_date date, p_requesting_employee_id uuid DEFAULT NULL::uuid)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  if p_requested_organization_id is null then raise exception 'Organization is required.'; end if;
  if not (
    admin.fn_can_access_organization(p_requested_organization_id)
    and admin.fn_has_interface_privilege_in_org(p_requested_organization_id, array['USER_CREATION_REQUESTS'], 'CREATE')
  ) then
    raise exception 'You do not have permission to submit user creation requests for this organization.';
  end if;

  if not exists (select 1 from admin.organization where organization_id = p_requested_organization_id and status = true) then
    raise exception 'The selected organization does not exist or is inactive.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' then raise exception 'First name is required.'; end if;
  if coalesce(btrim(p_last_name), '') = '' then raise exception 'Last name is required.'; end if;
  if coalesce(btrim(p_display_name), '') = '' then raise exception 'Display name is required.'; end if;
  if coalesce(btrim(p_personal_email), '') = '' then raise exception 'Personal email is required.'; end if;

  if p_requested_application_id is not null and not exists (
    select 1 from admin.organization_application
    where organization_id = p_requested_organization_id and application_id = p_requested_application_id and status = true
  ) then
    raise exception 'The selected application is not provisioned to the selected organization.';
  end if;

  if p_requested_role_id is not null and not exists (
    select 1 from admin.role
    where role_id = p_requested_role_id and status = true
      and (organization_id is null or organization_id = p_requested_organization_id)
      and (p_requested_application_id is null or application_id = p_requested_application_id)
  ) then
    raise exception 'The selected role does not belong to the selected organization and application.';
  end if;

  if p_manager_user_id is not null and not exists (select 1 from admin.app_user where user_id = p_manager_user_id and status = true) then
    raise exception 'The selected manager was not found or is inactive.';
  end if;

  if exists (
    select 1 from admin.user_creation_request
    where lower(personal_email) = lower(btrim(p_personal_email))
      and status not in ('Rejected', 'Retired', 'Provisioned')
  ) then
    raise exception 'There is already an open user creation request for this email address.';
  end if;

  -- ⚠️ 20260930220000: EMPLOYEE-ORIGINATED REQUESTS. p_requesting_employee_id travels only from
  --    wfo.fn_request_employee_login, which has already verified the employee exists, belongs to
  --    the requested organization, and has no linked login. Re-checked here anyway: this function
  --    has its own EXECUTE grant and must never trust a caller-supplied uuid on its word alone.
  if p_requesting_employee_id is not null and not exists (
    select 1 from wfo.wfo_employee
    where employee_id = p_requesting_employee_id
      and organization_id = p_requested_organization_id
      and app_user_id is null
  ) then
    raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status,
    requesting_employee_id
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted',
    p_requesting_employee_id
  )
  returning * into v_row;

  return v_row;
end;
$function$;

-- admin.fn_submit_user_creation_request_with_assignments  <- repo 20260927201600_d1_identity_request_integrity.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_submit_user_creation_request_with_assignments(p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_user_id bigint, p_requested_start_date date, p_assignments jsonb)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_request admin.user_creation_request;
  v_assignment record;
  v_first_assignment record;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then
    raise exception 'No active app user found for the caller.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' or coalesce(btrim(p_last_name), '') = ''
     or coalesce(btrim(p_display_name), '') = '' or coalesce(btrim(p_personal_email), '') = '' then
    raise exception 'First name, last name, display name, and personal email are required.';
  end if;
  if jsonb_typeof(p_assignments) <> 'array' or jsonb_array_length(p_assignments) = 0 then
    raise exception 'At least one organization/application/role assignment is required.';
  end if;

  select a.organization_id, a.application_id, a.role_id
    into v_first_assignment
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  limit 1;
  if v_first_assignment.organization_id is null or v_first_assignment.application_id is null or v_first_assignment.role_id is null then
    raise exception 'Every requested assignment must include an organization, application, and role.';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
    group by a.organization_id, a.application_id, a.role_id
    having count(*) > 1
  ) then
    raise exception 'Duplicate organization/application/role assignments are not allowed.';
  end if;

  for v_assignment in
    select a.organization_id, a.application_id, a.role_id
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  loop
    if v_assignment.organization_id is null or v_assignment.application_id is null or v_assignment.role_id is null then
      raise exception 'Every requested assignment must include an organization, application, and role.';
    end if;
    if not exists (
      select 1 from admin.fn_authorized_organizations() s
      where s.organization_id = v_assignment.organization_id
    ) or not admin.fn_has_interface_privilege_in_org(v_assignment.organization_id, array['USER_CREATION_REQUESTS'], 'CREATE') then
      raise exception 'You do not have permission to submit a user creation request for the selected organization.';
    end if;
    if not admin.fn_effective_organization_application(v_assignment.organization_id, v_assignment.application_id) then
      raise exception 'The selected application is not effectively provisioned to the selected organization.';
    end if;
    if not exists (
      select 1 from admin.role r
      where r.role_id = v_assignment.role_id
        and r.status = true
        and r.role_code <> 'ADMIN'
        and (r.organization_id is null or r.organization_id = v_assignment.organization_id)
        and (r.application_id is null or r.application_id = v_assignment.application_id)
    ) then
      raise exception 'The selected role is not assignable in the selected organization and application.';
    end if;
  end loop;

  if p_manager_user_id is not null and not exists (
    select 1
    from admin.user_organization m
    where m.user_id = p_manager_user_id
      and m.organization_id = v_first_assignment.organization_id
      and m.status = true
  ) then
    raise exception 'The selected manager is not active in the requested organization.';
  end if;

  if exists (
    select 1 from admin.user_creation_request r
    where r.requested_organization_id = v_first_assignment.organization_id
      and lower(btrim(r.personal_email)) = lower(btrim(p_personal_email))
      and r.status not in ('Rejected', 'Retired', 'Activated')
  ) then
    raise exception 'There is already an open user creation request for this email in the selected organization.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status
  ) values (
    v_first_assignment.organization_id, v_first_assignment.application_id, v_first_assignment.role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted'
  ) returning * into v_request;

  insert into admin.user_creation_request_assignment (
    user_creation_request_id, organization_id, application_id, role_id, status
  )
  select v_request.user_creation_request_id, a.organization_id, a.application_id, a.role_id, true
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint);

  insert into admin.user_creation_request_status_history (
    user_creation_request_id, previous_status, next_status, changed_by_user_id, changed_at
  ) values (
    v_request.user_creation_request_id, null, 'Submitted', v_caller_user_id, now()
  );

  return v_request;
end
$function$;

-- admin.fn_switch_application  <- repo 20260930210000_organization_lifecycle_status_and_deletion.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_switch_application(p_application_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where user_id = v_user_id;
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  -- ⚠️ 20260930210000: THE NEW CHECK. Everything below is unchanged; this refusal
  --    fires even for a session that switched into the organization while it was
  --    still effectively active.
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
    where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
  ) into v_authorized;

  if admin.fn_is_confirmed_administrator() then
    -- Root: once confirmed administrator in the active organization (now any
    -- active org, not just the provider), any application already verified
    -- as provisioned to that organization above is a valid switch target.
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

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$;

-- admin.fn_switch_organization  <- repo 20260930210000_organization_lifecycle_status_and_deletion.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION admin.fn_switch_organization(p_organization_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_user_id bigint;
  v_is_member boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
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
    null; -- effective-status check above already covers Root's eligibility here.
  else
    select exists (
      select 1 from admin.user_organization
      where user_id = v_user_id and organization_id = p_organization_id and status = true
    ) into v_is_member;

    if not v_is_member then
      raise exception 'You are not a member of this organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, p_organization_id, null, now())
  on conflict (user_id) do update
  set active_organization_id = excluded.active_organization_id,
      active_application_id = null,
      updated_at = now();
end;
$function$;

-- admin.fn_sync_role_holders  <- live capture (repo text differs from live)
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
            ur.organization_id

        FROM admin.user_role ur

        WHERE ur.role_id = p_role_id

    LOOP

        -- ------------------------------------------------------------
        -- If holder relationship itself is no longer valid, remove
        -- active materialized rows for that holder.
        -- ------------------------------------------------------------

        IF NOT EXISTS (
            SELECT 1
            FROM admin.app_user au
            WHERE au.user_id = v_holder.user_id
              AND au.status = true
        )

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
            v_holder.user_id,
            p_role_id,
            v_holder.organization_id,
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

-- wfo.fn_current_employee_id  <- repo 20260930130000_wfo_hire_employee_foundation.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION wfo.fn_current_employee_id()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
  select e.employee_id
  from wfo.wfo_employee e
  where e.app_user_id = admin.fn_caller_user_id()
    and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated'
  order by e.created_at desc
  limit 1;
$function$;

-- wfo.fn_hire_employee  <- repo 20260930160000_wfo_hire_employee_app_user_link.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION wfo.fn_hire_employee(p_payload jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_app_user_id bigint := nullif(p_payload ->> 'app_user_id', '')::bigint;
  v_personal jsonb := p_payload -> 'personal';
  v_contact jsonb := p_payload -> 'contact';
  v_address jsonb := p_payload -> 'address';
  v_compensation jsonb := p_payload -> 'compensation';
begin
  if v_org is null then
    raise exception 'No active organization for this session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    raise exception 'Not authorized to create an employee in this organization.' using errcode = '42501';
  end if;
  if coalesce(p_payload ->> 'first_name', '') = '' or coalesce(p_payload ->> 'last_name', '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'work_email', '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'hire_date', '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;

  -- "Convert App User to Employee": the App User must belong to THIS organization (never trust
  -- the browser beyond the id itself) and must not already be the current employment of someone
  -- else here -- the partial unique index (organization_id, app_user_id) where not terminated is
  -- the final backstop, this is the friendly pre-check.
  if v_app_user_id is not null then
    if not exists (select 1 from admin.user_organization uo where uo.user_id = v_app_user_id and uo.organization_id = v_org and uo.status) then
      raise exception 'That app user does not belong to this organization.' using errcode = '42501';
    end if;
    if exists (select 1 from wfo.wfo_employee e where e.app_user_id = v_app_user_id and e.organization_id = v_org and e.employment_status <> 'terminated') then
      raise exception 'That app user is already linked to a current employee in this organization.' using errcode = '23505';
    end if;
  end if;

  insert into wfo.wfo_employee (
    organization_id, app_user_id, first_name, middle_name, last_name, preferred_name, work_email, work_phone,
    title, department_id, job_id, manager_employee_id, employment_type, employment_status,
    hire_date, last_working_date, work_location, previous_employee_id
  ) values (
    v_org, v_app_user_id,
    p_payload ->> 'first_name', p_payload ->> 'middle_name', p_payload ->> 'last_name', p_payload ->> 'preferred_name',
    p_payload ->> 'work_email', p_payload ->> 'work_phone',
    p_payload ->> 'title',
    nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, nullif(p_payload ->> 'manager_employee_id', '')::uuid,
    coalesce(p_payload ->> 'employment_type', 'employee'), coalesce(p_payload ->> 'employee_status', 'active'),
    (p_payload ->> 'hire_date')::date, nullif(p_payload ->> 'last_working_date', '')::date, p_payload ->> 'work_location',
    nullif(p_payload ->> 'previous_employee_id', '')::uuid
  ) returning employee_id into v_employee_id;

  if nullif(p_payload ->> 'department_id', '') is not null or nullif(p_payload ->> 'job_id', '') is not null then
    insert into wfo.wfo_employee_job_history (organization_id, employee_id, department_id, job_id, effective_from, change_reason)
    values (v_org, v_employee_id, nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;
  if nullif(p_payload ->> 'manager_employee_id', '') is not null then
    insert into wfo.wfo_employee_manager_history (organization_id, employee_id, manager_employee_id, effective_from, change_reason)
    values (v_org, v_employee_id, (p_payload ->> 'manager_employee_id')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;

  if v_personal is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_PERSONAL']::text[], 'CREATE') then
    insert into wfo.wfo_employee_personal (organization_id, employee_id, date_of_birth, gender, marital_status, nationality, personal_email, personal_phone)
    values (v_org, v_employee_id, nullif(v_personal ->> 'date_of_birth', '')::date, v_personal ->> 'gender', v_personal ->> 'marital_status', v_personal ->> 'nationality', v_personal ->> 'personal_email', v_personal ->> 'personal_phone');
  end if;

  if v_contact is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary)
    values (v_org, v_employee_id, coalesce(v_contact ->> 'contact_type', 'phone'), coalesce(v_contact ->> 'contact_usage', 'personal'), v_contact ->> 'contact_value', true);
  end if;

  if v_address is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, address_line2, city_name, state_id, postal_code, country_id, is_primary)
    values (v_org, v_employee_id, coalesce(v_address ->> 'address_type', 'home'), v_address ->> 'address_line1', v_address ->> 'address_line2', v_address ->> 'city_name', nullif(v_address ->> 'state_id', '')::bigint, v_address ->> 'postal_code', nullif(v_address ->> 'country_id', '')::bigint, true);
  end if;

  if v_compensation is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE') then
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason)
    values (v_org, v_employee_id, coalesce(v_compensation ->> 'compensation_type', 'base_salary'), (v_compensation ->> 'amount')::numeric, coalesce(v_compensation ->> 'currency_code', 'USD'), (p_payload ->> 'hire_date')::date, 'hire');
  end if;

  return v_employee_id;
end;
$function$;

-- wfo.fn_link_employee_login  <- repo 20260930130000_wfo_hire_employee_foundation.sql (md5-identical to live)
CREATE OR REPLACE FUNCTION wfo.fn_link_employee_login(p_employee_id uuid, p_user_id bigint)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'Not authorized to link a login for this employee.' using errcode = '42501';
  end if;
  if not exists (select 1 from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org) then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if not exists (select 1 from admin.user_organization uo where uo.user_id = p_user_id and uo.organization_id = v_org and uo.status) then
    raise exception 'That login does not belong to this organization.' using errcode = '42501';
  end if;
  if exists (select 1 from wfo.wfo_employee where app_user_id = p_user_id and organization_id = v_org and employment_status <> 'terminated' and employee_id <> p_employee_id) then
    raise exception 'That login is already linked to another active employee.' using errcode = '23505';
  end if;

  update wfo.wfo_employee set app_user_id = p_user_id where employee_id = p_employee_id and organization_id = v_org;
end;
$function$;

-- ============================================================================================
-- STEP 3: DROP THE FUNCTIONS THE MIGRATION INTRODUCED. Nothing restored above references them. The
-- bigint overloads of fn_user_holds_admin_role / fn_effective_interface_privileges were never touched.
-- ============================================================================================
drop function if exists admin.fn_sync_employee_auth_user_id();
drop function if exists admin.fn_assert_identity_pair();
drop function if exists admin.fn_effective_interface_privileges(uuid, bigint);
drop function if exists admin.fn_user_holds_admin_role(uuid);
drop function if exists admin.fn_legacy_user_id_for(uuid);
drop function if exists admin.fn_auth_user_is_active(uuid);

-- ============================================================================================
-- STEP 4: DROP THE COLUMNS AND INDEXES THE MIGRATION ADDED (L1). Only additive objects; every legacy
-- column and admin.app_user.auth_user_id / uq_app_user_auth_user_id_not_null are left exactly as they are.
-- ============================================================================================
drop index if exists wfo.wfo_employee_auth_user_id_key;
alter table wfo.wfo_employee drop column if exists auth_user_id;

alter table admin.user_creation_request
  drop column if exists requested_by_auth_user_id,
  drop column if exists approved_by_auth_user_id,
  drop column if exists rejected_by_auth_user_id,
  drop column if exists provisioned_by_auth_user_id,
  drop column if exists manager_auth_user_id;

alter table admin.access_change_audit
  drop column if exists actor_auth_user_id,
  drop column if exists target_auth_user_id;

drop index if exists admin.user_context_auth_user_id_key;
alter table admin.user_context drop column if exists auth_user_id;

alter table admin.user_organization drop column if exists auth_user_id;

alter table admin.user_role
  drop column if exists auth_user_id,
  drop column if exists assigned_by_auth_user_id;

-- ============================================================================================
-- STEP 5: POST-CONDITIONS. The rollback verifies itself in its own transaction and aborts if any is false.
-- ============================================================================================
do $$
declare
  r record;
  v_cur text;
  v_n bigint;
begin
  for r in
    select * from (values
      ('admin.fn_approve_user_creation_request(bigint)', 'aab62c0cf3993c032a4dcf6a90c921c9'),
      ('admin.fn_assign_access(bigint[],bigint[],bigint)', '9598e37f7642dcc727d4b7baf359a1fd'),
      ('admin.fn_authorized_organizations()', '937e924239dd9da0bd536a5e82cad299'),
      ('admin.fn_caller_organization_id()', '3c806dd607264a10c8afc282dcf99601'),
      ('admin.fn_can_access_organization(bigint)', 'aca8fea19e95bebeec48c5211c50e50b'),
      ('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])', '23a5e80a051b6159ca31e8e66104d604'),
      ('admin.fn_create_app_user_profile(uuid,bigint,text,text,text,text,bigint)', 'ad32637a1dee49fcbddc7c0a14ff208f'),
      ('admin.fn_current_user_role_codes()', '435a50d1895c9b2ec27976b7307622f7'),
      ('admin.fn_grant_application_admin_access_core(bigint,bigint)', '772f76949525767e4b71b5cbab456428'),
      ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)', '0fff2ffea9ea2abd03ab9b4410497f85'),
      ('admin.fn_is_confirmed_administrator()', 'c6dfa3a7186c2b64d37ae52be02ce0cc'),
      ('admin.fn_may_impersonate_in_org(bigint,bigint)', 'f2e42ffdb67951623c445782b61debf4'),
      ('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)', 'ad711b386070268f42a460c429107ffd'),
      ('admin.fn_provision_app_user_from_request(bigint)', 'c37b72ef3689bcbb0e88aa57fd8365a3'),
      ('admin.fn_reject_user_creation_request(bigint,text)', '583e323b72c7113e15603a70c4c73f79'),
      ('admin.fn_remove_access(bigint,bigint,bigint)', '73d6ed90f1aceb22a00bc09b9d6235f5'),
      ('admin.fn_set_user_organization_membership_status(bigint,bigint,boolean)', 'e60516eae32ec9d54345b1994ce21138'),
      ('admin.fn_submit_user_creation_request(bigint,bigint,bigint,text,text,text,text,text,text,text,bigint,date,uuid)', '92263f5743af240519a3b64f376bbb76'),
      ('admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb)', 'ee1689d512dc8c2a8225c49d87822536'),
      ('admin.fn_switch_application(bigint)', 'ee4c574e993d06a621aff6773d4be5d1'),
      ('admin.fn_switch_organization(bigint)', '24320eee4fc864a2af8d9cfa08fb0778'),
      ('admin.fn_sync_role_holders(bigint)', 'ac11fb4fcf6f9f43e842c8ee045060a4'),
      ('wfo.fn_current_employee_id()', '685cc68c2517d11a77eebef9a1683dbd'),
      ('wfo.fn_hire_employee(jsonb)', 'cc1d41d3532c320b9220b8fda08eb79b'),
      ('wfo.fn_link_employee_login(uuid,bigint)', 'a3cc6702536ae8feb3e55fb2508c3875')
    ) as v(fn, pre_md5)
  loop
    select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure(r.fn);
    if v_cur is distinct from r.pre_md5 then
      raise exception 'Rollback post-condition failed: % was not restored to its captured live body.', r.fn;
    end if;
  end loop;

  select count(*) into v_n from information_schema.columns
   where (table_schema, table_name) in (('admin','user_role'),('admin','user_organization'),('admin','user_context'),
                                        ('admin','access_change_audit'),('admin','user_creation_request'),('wfo','wfo_employee'))
     and column_name like '%auth_user_id';
  if v_n <> 0 then
    raise exception 'Rollback post-condition failed: % *auth_user_id column(s) still present.', v_n;
  end if;

  if to_regprocedure('admin.fn_auth_user_is_active(uuid)') is not null
     or to_regprocedure('admin.fn_legacy_user_id_for(uuid)') is not null
     or to_regprocedure('admin.fn_sync_employee_auth_user_id()') is not null
     or to_regprocedure('admin.fn_assert_identity_pair()') is not null
     or to_regprocedure('admin.fn_user_holds_admin_role(uuid)') is not null
     or to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is not null then
    raise exception 'Rollback post-condition failed: an introduced function is still present.';
  end if;

  if not exists (select 1 from pg_indexes where schemaname = 'admin' and indexname = 'uq_app_user_auth_user_id_not_null') then
    raise exception 'Rollback post-condition failed: admin.app_user''s pre-existing unique index on auth_user_id is missing.';
  end if;
end $$;

commit;

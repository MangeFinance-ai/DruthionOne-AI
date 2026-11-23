-- Druthion One -- make admin.fn_assign_access's per-interface grant materialization concurrency-safe.
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
-- Confirmed live, for a real record (Kashi Co., organization_id 86, its Organization
-- Administrator's Auth identity): most of her ROOT-interface ORG_ADMIN grant rows exist 3-4
-- times over as separate, active admin.user_role rows (18 of 24 interfaces at 3x, two at 4x,
-- two at 1x -- an UNEVEN pattern, not a clean "N retries", which is itself evidence of a race
-- rather than N sequential resubmits).
--
-- Root cause: the INSERT in admin.fn_assign_access's inner loop (per target user, per
-- organization) guards against re-granting an already-active row with
-- `WHERE ... AND NOT EXISTS (SELECT 1 FROM admin.user_role existing WHERE ...)`. That guard is
-- correct for a SINGLE call, but under READ COMMITTED (Postgres's default, and this database's),
-- two concurrent transactions calling fn_assign_access for the SAME (auth_user_id,
-- organization_id, role_id) -- e.g. two overlapping invocations of
-- admin.fn_complete_organization_setup for the same onboarding submission, or its own call into
-- admin.fn_grant_application_admin_access_core for a second application in the same request --
-- each take their own snapshot; neither sees the other's not-yet-committed rows, so the NOT
-- EXISTS check passes for both, and both insert. admin.user_role has no uniqueness constraint on
-- this natural key (auth_user_id, organization_id, role_id, interface_id) at all today, so
-- neither insert fails -- they just both succeed, silently, as the duplicate rows observed prove.
--
-- ⚠️ WHY NOT A UNIQUE INDEX INSTEAD (the more obviously "database-enforced" fix). Confirmed live:
--    admin.user_role ALREADY HAS duplicate active rows for this natural key (the Kashi Co. case
--    above). `CREATE UNIQUE INDEX` refuses to build over data that already violates it -- so
--    adding the constraint here, before that data is cleaned up, would make this very migration
--    fail outright on the live database. Deduplicating first is EXPLICITLY OUT OF SCOPE for this
--    migration (the existing duplicates are left untouched pending a separate, reviewed
--    deduplication migration with its own before/after privilege comparison and rollback
--    condition -- see the accompanying report). This migration stops NEW duplication only, via a
--    transaction-scoped advisory lock, which needs no index and cannot be blocked by dirty data.
--    The unique index remains the right long-term defense-in-depth addition, layered on top of
--    this lock once the existing rows are clean.
--
-- ⚠️ THE LOCK IS KEYED ON THE NATURAL ASSIGNMENT KEY, NOT ON A ROW OR A CALL. `(auth_user_id,
--    organization_id, role_id)` is the grain admin.user_role's own duplicates above violate at
--    (the interface_id varies per row within one grant; the natural key that must be
--    single-writer is the (identity, org, role) TRIPLE, because one call to fn_assign_access
--    materializes every interface for that triple in one INSERT...SELECT). Two concurrent callers
--    for the SAME triple now serialize: the first to acquire the lock runs its INSERT and holds
--    the lock until its transaction ends; the second blocks, then -- once unblocked -- its own
--    NOT EXISTS check correctly sees the first caller's now-committed rows and skips them, exactly
--    as the single-caller case already worked. Two callers for DIFFERENT triples never contend.
--
-- ⚠️ pg_advisory_xact_lock, NOT pg_advisory_lock. Transaction-scoped: released automatically at
--    commit or rollback, never needs an explicit unlock, and can never be left held by a crashed
--    or disconnected session.
--
-- ⚠️ TWO-KEY FORM, NOT A SINGLE HASHTEXT OF THE CONCATENATED STRING. A single hashtext(a || ':' ||
--    b || ':' || c) risks an unrelated advisory-lock domain elsewhere in this database (e.g. the
--    bootstrap flow's pg_advisory_xact_lock(hashtext('druthion_bootstrap'))) colliding with this
--    one by coincidence. The two-int-key overload namespaces this lock under a fixed first key
--    (hashtext of a literal, unique-to-this-fix string) so a collision would require BOTH keys to
--    coincidentally match, not just one.
--
-- This is the ONLY change in this migration -- everything else in the function body, including
-- every existing comment, is byte-identical to the live version captured below.
--
-- Reversible: supabase/rollbacks/20260930351000_assign_access_concurrent_grant_lock_rollback.sql
--
-- Do NOT widen, weaken or remove any existing check in this function -- see CLAUDE.md Rule 2.

begin;

-- ============================================================================================
-- PART 0 -- pre-image capture, by oid
-- ============================================================================================
create temporary table _p351_pre on commit drop as
select p.oid as fn_oid,
       p.oid::regprocedure::text as signature,
       md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p
where p.oid = to_regprocedure('admin.fn_assign_access(bigint[],bigint[],bigint)');

-- ============================================================================================
-- PART 1 -- preflight
-- ============================================================================================
do $preflight$
declare
  v_old_md5 text;
begin
  if (select count(*) from _p351_pre) <> 1 then
    raise exception 'admin.fn_assign_access(bigint[],bigint[],bigint) was not found. Nothing was changed.';
  end if;
  select body_md5 into v_old_md5 from _p351_pre;
  raise notice 'Preflight passed. Current admin.fn_assign_access body md5 = %.', v_old_md5;
end $preflight$;

-- ============================================================================================
-- PART 2 -- the fix: one advisory-lock statement inserted immediately after v_target_auth_user_id
-- is resolved, before either the membership check or the INSERT. Otherwise byte-identical to the
-- live body captured above (including every pre-existing comment, unchanged).
-- ============================================================================================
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
    v_target_auth_user_id uuid;

    v_created_total integer := 0;
    v_skipped_total integer := 0;
    v_row_count integer;

    v_invalid_user_ids bigint[];
    v_invalid_org_ids bigint[];
    v_unlinked_user_ids bigint[];

BEGIN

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


    -- ⚠️ Phase 1, Item D: caller identity no longer resolved via admin.app_user. v_caller_id is
    -- kept ONLY as the value the legacy admin.user_role.assigned_by compatibility column still
    -- carries -- the actual authorization decisions below (fn_user_holds_admin_role,
    -- fn_can_access_organization, fn_has_interface_privilege_in_org) already take auth.uid()
    -- directly and never consult v_caller_id.
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION
            'Authentication is required.';
    END IF;

    -- ⚠️ Phase 1.1, D3/D4: the caller must be an ACTIVE ACCOUNT (Auth-side, plus the deny-only legacy
    --    deactivation flag -- the live version required app_user.status = true here). A missing legacy
    --    profile row does NOT fail the operation: v_caller_id is a nullable compatibility value for
    --    user_role.assigned_by only.
    IF NOT admin.fn_auth_user_is_active(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;

    v_caller_id := admin.fn_legacy_user_id_for(auth.uid());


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


    IF EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.role_code = 'ADMIN'
          AND r.status = true
    )
    -- ⚠️ 20260930230000: auth.uid() DIRECTLY -- fn_user_holds_admin_role now takes the caller's
    --    auth identity, not a resolved app_user bigint.
    AND NOT admin.fn_user_holds_admin_role(auth.uid())
    THEN

        RAISE EXCEPTION
            'Only a confirmed System Administrator may assign the ADMIN role.';

    END IF;


    SELECT array_agg(DISTINCT u)
    INTO v_invalid_user_ids

    FROM unnest(p_user_ids) AS x(u)

    -- ⚠️ Phase 1.1, D4: a target is invalid when the frontend-supplied bigint resolves to no profile
    --    (the boundary translation below cannot proceed) or to a LINKED login that is not an active
    --    account. A profile with no linked login passes here and is refused, with a clearer message,
    --    by the unlinked check that follows.
    WHERE NOT EXISTS (
        SELECT 1
        FROM admin.app_user au
        WHERE au.user_id = u
          AND (
              au.auth_user_id IS NULL
              OR admin.fn_auth_user_is_active(au.auth_user_id)
          )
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


    -- ⚠️ 20260930230000: admin.user_role.auth_user_id is NOT NULL as of this migration, and it is
    -- resolved below from the target's admin.app_user row. A user provisioned through the "user
    -- creation request" path can have status = true with auth_user_id still null (no Auth account
    -- until they accept their invitation) -- without this check, such a target would hit the raw
    -- NOT NULL constraint on INSERT instead of a message that says what to do about it.
    SELECT array_agg(DISTINCT u)
    INTO v_unlinked_user_ids

    FROM unnest(p_user_ids) AS x(u)

    WHERE EXISTS (
        SELECT 1
        FROM admin.app_user au
        WHERE au.user_id = u
          AND au.auth_user_id IS NULL
    );


    IF v_unlinked_user_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested users do not yet have a linked login and cannot be granted access until they accept their invitation.'
        USING DETAIL =
            jsonb_build_object(
                'unlinked_user_ids',
                v_unlinked_user_ids
            )::text;

    END IF;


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


    FOREACH v_org_id IN ARRAY p_organization_ids
    LOOP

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


        FOREACH v_user_id IN ARRAY p_user_ids
        LOOP

            -- ⚠️ Phase 1, Item D: translate the bigint target to its auth_user_id ONCE here (this
            -- IS the RPC-boundary translation Item D asks for -- admin.app_user is the only
            -- authoritative bigint-to-uuid map, so reading it for this one purpose is not an
            -- authorization check, it's identity resolution). Every check and write below that
            -- concerns THIS target uses v_target_auth_user_id, never v_user_id, from here on.
            SELECT au.auth_user_id INTO v_target_auth_user_id
            FROM admin.app_user au
            WHERE au.user_id = v_user_id;

            -- ⚠️ 20260930351000: SERIALIZE per (identity, organization, role) BEFORE the
            --    check-then-insert below. This is the natural key a "no rows exist yet" check and
            --    a subsequent INSERT must be read-and-written atomically for; without this lock,
            --    two concurrent callers for the SAME triple can both pass the NOT EXISTS guard
            --    further down and both insert, producing duplicate active rows. Confirmed live:
            --    this is exactly what happened for Kashi Co.'s Organization Administrator. See
            --    migration 20260930351000's header for why this is a transaction-scoped advisory
            --    lock rather than a unique index (existing duplicate data blocks building one).
            PERFORM pg_advisory_xact_lock(
                hashtext('admin.fn_assign_access:user_role_natural_key'),
                hashtext(coalesce(v_target_auth_user_id::text, '') || ':' || v_org_id::text || ':' || p_role_id::text)
            );

            IF NOT EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
            )
            AND NOT EXISTS (
                SELECT 1

                FROM admin.user_organization uo

                WHERE uo.auth_user_id = v_target_auth_user_id
                  AND uo.organization_id = v_org_id
                  AND uo.status = true
            )
            THEN

                RAISE EXCEPTION
                    'User % is not an active member of organization %.',
                    v_user_id,
                    v_org_id;

            END IF;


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


                IF EXISTS (
                    SELECT 1
                    FROM admin.user_role ur
                    WHERE ur.auth_user_id = v_target_auth_user_id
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


            -- ⚠️ 20260930230000: auth_user_id AND assigned_by_auth_user_id ADDED. Resolved once
            --    per target user via a scalar subquery -- the target's app_user row is already
            --    guaranteed to exist and be active by the validation above.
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
                v_user_id,
                v_target_auth_user_id,
                p_role_id,
                v_org_id,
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

                  WHERE existing.auth_user_id = v_target_auth_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;

            v_created_total :=
                v_created_total + v_row_count;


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

                  WHERE existing.auth_user_id = v_target_auth_user_id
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

comment on function admin.fn_assign_access(bigint[], bigint[], bigint) is
  '20260930351000: serializes per (auth_user_id, organization_id, role_id) via pg_advisory_xact_lock before the existing NOT-EXISTS-guarded insert, closing a confirmed-live concurrent-duplicate gap. No unique index yet -- existing duplicate data blocks one; see migration header. All other behaviour byte-identical to the pre-image.';

-- ============================================================================================
-- PART 3 -- postconditions
-- ============================================================================================
do $postcheck$
declare
  v_oid oid := to_regprocedure('admin.fn_assign_access(bigint[],bigint[],bigint)');
  v_pre_oid oid;
  v_src text;
begin
  select fn_oid into v_pre_oid from _p351_pre;
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: admin.fn_assign_access oid missing or changed. Rolling back.';
  end if;

  select prosrc into v_src from pg_proc where oid = v_oid;
  if v_src not like '%pg_advisory_xact_lock(%hashtext(''admin.fn_assign_access:user_role_natural_key'')%' then
    raise exception 'Postcondition failed: the advisory lock is not present in the replaced body. Rolling back.';
  end if;
  if v_src not like '%New global ADMIN anchors must be created through the dedicated Platform Administrator workflow.%' then
    raise exception 'Postcondition failed: an unrelated part of the body was lost. Rolling back.';
  end if;
  if v_src not like '%Global ADMIN may only be anchored to DRUTHION_PLATFORM.%' then
    raise exception 'Postcondition failed: an unrelated part of the body was lost. Rolling back.';
  end if;

  -- Grants unchanged.
  if not exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_assign_access' and grantee = 'authenticated' and privilege_type = 'EXECUTE'
  ) then
    raise exception 'Postcondition failed: authenticated no longer has EXECUTE on admin.fn_assign_access. Rolling back.';
  end if;

  raise notice 'Postconditions passed. admin.fn_assign_access now serializes per (auth_user_id, organization_id, role_id) before its existing insert guard.';
end $postcheck$;

commit;

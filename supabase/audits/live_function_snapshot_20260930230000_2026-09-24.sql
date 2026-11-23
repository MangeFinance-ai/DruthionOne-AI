-- ============================================================================================
-- LIVE FUNCTION SNAPSHOT -- READ-ONLY EVIDENCE. NOT A MIGRATION. DO NOT APPLY.
--
-- Project    : DruthionOne (ftvphmlllttgtpmmgzvp)            [the only project touched]
-- Captured   : 2026-09-24, before migration 20260930230000_auth_uuid_identity_core.sql was
--              applied (it has NOT been applied -- see "State of the live database" below).
-- Method     : pg_get_functiondef(oid) over the Supabase MCP, read-only SELECTs only. Nothing was
--              written to the database. The file text below is the pg_get_functiondef output for
--              each function, with a trailing ";" added so the file stays parseable.
-- Purpose    : the rollback (supabase/rollbacks/20260930230000_auth_uuid_identity_core_rollback.sql)
--              restores these definitions, not definitions reconstructed from repository history.
--              Repository history was proven unreliable here: the CLI migration ledger lists 19
--              versions ending at 20260924053628 although the live schema contains objects from
--              migrations through 20260930220000, so "the ledger says nothing is applied" is not
--              evidence of anything. This file is.
--
-- HOW TO VERIFY A FUNCTION BELOW AGAINST THE LIVE DATABASE (read-only):
--   select md5(replace(prosrc, E'\r', '')) from pg_proc
--    where oid = 'admin.fn_assign_access(bigint[],bigint[],bigint)'::regprocedure;
--   and compare with the "prosrc md5" printed above each function.
--
-- LINE ENDINGS: admin.fn_authorized_organizations() is stored live with CRLF line endings inside
--   its body (cause not established). This file stores it LF-normalised;
--   the md5 given is of the LF-normalised text and the raw (CRLF) md5 is given beside it. The two
--   are the same function -- whitespace only.
--
-- STATE OF THE LIVE DATABASE AT CAPTURE (evidence that 20260930230000 is not applied):
--   * admin.user_role / user_organization / user_context / access_change_audit /
--     user_creation_request / wfo.wfo_employee have NO auth_user_id-style columns;
--   * admin.fn_legacy_user_id_for, the (uuid) overloads of admin.fn_user_holds_admin_role and
--     admin.fn_effective_interface_privileges, admin.fn_sync_employee_auth_user_id and trigger
--     trg_app_user_auth_user_id_sync do not exist;
--   * admin.fn_can_access_organization / fn_authorized_organizations / fn_switch_organization
--     still key on admin.fn_caller_user_id() and user_id (bodies below).
--   * admin.app_user: 8 rows, 0 without auth_user_id, all status = true; 0 Auth users banned or
--     soft-deleted.
--   * admin.fn_bootstrap_register_administrator and admin.fn_platform_initialized DO NOT EXIST
--     live (the bootstrap-administrator Edge Function is deployed but calls RPCs that are absent).
-- ============================================================================================

-- --------------------------------------------------------------------------------------------
-- 1. admin.fn_can_access_organization(bigint)
--    prosrc md5 (CR-stripped) : aca8fea19e95bebeec48c5211c50e50b
--    prosrc md5 (raw)         : aca8fea19e95bebeec48c5211c50e50b
--    md5(pg_get_functiondef)  : c8e2d481d94ec16353660df24fe2942b  (reproduced exactly from the text below)
--    body length              : 1706 chars
-- --------------------------------------------------------------------------------------------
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

-- --------------------------------------------------------------------------------------------
-- 2. admin.fn_authorized_organizations()
--    prosrc md5 (CR-stripped) : 937e924239dd9da0bd536a5e82cad299
--    prosrc md5 (raw, CRLF)   : 96aea038c2278ae02f01a9418dfbab48
--    md5(pg_get_functiondef)  : 11c4eb0b71e1091258c11bdeb1a4ea1d  (CRLF-preserving; file text is LF-normalised)
--    body length              : 8300 chars
-- --------------------------------------------------------------------------------------------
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

-- --------------------------------------------------------------------------------------------
-- 3. admin.fn_switch_organization(bigint)
--    prosrc md5 (CR-stripped) : 24320eee4fc864a2af8d9cfa08fb0778
--    prosrc md5 (raw)         : 24320eee4fc864a2af8d9cfa08fb0778
--    md5(pg_get_functiondef)  : 73d3ec5bd4455d4b1133060c01034d16  (reproduced exactly from the text below)
--    body length              : 1444 chars
-- --------------------------------------------------------------------------------------------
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

-- --------------------------------------------------------------------------------------------
-- 4. admin.fn_switch_application(bigint)
--    prosrc md5 (CR-stripped) : ee4c574e993d06a621aff6773d4be5d1
--    prosrc md5 (raw)         : ee4c574e993d06a621aff6773d4be5d1
--    md5(pg_get_functiondef)  : 6cfd90838a221340da17bcca2b675a48  (reproduced exactly from the text below)
--    body length              : 2669 chars
-- --------------------------------------------------------------------------------------------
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

-- --------------------------------------------------------------------------------------------
-- 5. admin.fn_assign_access(bigint[],bigint[],bigint)
--    prosrc md5 (CR-stripped) : 9598e37f7642dcc727d4b7baf359a1fd
--    prosrc md5 (raw)         : 9598e37f7642dcc727d4b7baf359a1fd
--    md5(pg_get_functiondef)  : 6cdb2ccef2e2a87ee5275d2288472359  (reproduced exactly from the text below)
--    body length              : 14384 chars
-- --------------------------------------------------------------------------------------------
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

-- --------------------------------------------------------------------------------------------
-- 6. admin.fn_remove_access(bigint,bigint,bigint)
--    prosrc md5 (CR-stripped) : 73d6ed90f1aceb22a00bc09b9d6235f5
--    prosrc md5 (raw)         : 73d6ed90f1aceb22a00bc09b9d6235f5
--    md5(pg_get_functiondef)  : 289934d3c9c0c753014e2c8949b1f848  (reproduced exactly from the text below)
--    body length              : 4550 chars
-- --------------------------------------------------------------------------------------------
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

-- ============================================================================================
-- APPENDIX A -- every other live function that 20260930230000 replaces, with the md5 of its live
-- body. The rollback embeds each of these verbatim; each embedded body was asserted equal to the
-- md5 below before the rollback file was generated. "source" says where the verified text came
-- from: repository text that is byte-identical to live, or a direct live capture where the
-- repository text had drifted from live.
-- ============================================================================================
--   admin.fn_approve_user_creation_request                   aab62c0cf3993c032a4dcf6a90c921c9  repo 20260926160000_restore_user_creation_request_functions.sql (md5-identical to live)
--   admin.fn_caller_organization_id                          3c806dd607264a10c8afc282dcf99601  live capture (repo text differs from live)
--   admin.fn_complete_organization_onboarding                23a5e80a051b6159ca31e8e66104d604  repo 20260927201000_onboarding_provision_before_role.sql (md5-identical to live)
--   admin.fn_create_app_user_profile                         ad32637a1dee49fcbddc7c0a14ff208f  repo 20260929100300_create_app_user_profile.sql (md5-identical to live)
--   admin.fn_current_user_role_codes                         435a50d1895c9b2ec27976b7307622f7  repo 20260911132000_current_user_role_codes.sql (md5-identical to live)
--   admin.fn_grant_application_admin_access_core             772f76949525767e4b71b5cbab456428  live capture (repo text differs from live)
--   admin.fn_has_interface_privilege_in_org                  0fff2ffea9ea2abd03ab9b4410497f85  repo 20260906150000_access_control_workspace.sql (md5-identical to live)
--   admin.fn_is_confirmed_administrator                      c6dfa3a7186c2b64d37ae52be02ce0cc  repo 20260926120000_system_administrator_full_access.sql (md5-identical to live)
--   admin.fn_may_impersonate_in_org                          f2e42ffdb67951623c445782b61debf4  repo 20260929100400_impersonation_role_gate.sql (md5-identical to live)
--   admin.fn_onboard_organization                            ad711b386070268f42a460c429107ffd  repo 20260930220000_application_provisioning_admin_grant.sql (md5-identical to live)
--   admin.fn_provision_app_user_from_request                 c37b72ef3689bcbb0e88aa57fd8365a3  repo 20260930220000_application_provisioning_admin_grant.sql (md5-identical to live)
--   admin.fn_reject_user_creation_request                    583e323b72c7113e15603a70c4c73f79  repo 20260926160000_restore_user_creation_request_functions.sql (md5-identical to live)
--   admin.fn_set_user_organization_membership_status         e60516eae32ec9d54345b1994ce21138  repo 20260927201600_d1_identity_request_integrity.sql (md5-identical to live)
--   admin.fn_submit_user_creation_request                    92263f5743af240519a3b64f376bbb76  repo 20260930220000_application_provisioning_admin_grant.sql (md5-identical to live)
--   admin.fn_submit_user_creation_request_with_assignments   ee1689d512dc8c2a8225c49d87822536  repo 20260927201600_d1_identity_request_integrity.sql (md5-identical to live)
--   admin.fn_sync_role_holders                               ac11fb4fcf6f9f43e842c8ee045060a4  live capture (repo text differs from live)
--   wfo.fn_current_employee_id                               685cc68c2517d11a77eebef9a1683dbd  repo 20260930130000_wfo_hire_employee_foundation.sql (md5-identical to live)
--   wfo.fn_hire_employee                                     cc1d41d3532c320b9220b8fda08eb79b  repo 20260930160000_wfo_hire_employee_app_user_link.sql (md5-identical to live)
--   wfo.fn_link_employee_login                               a3cc6702536ae8feb3e55fb2508c3875  repo 20260930130000_wfo_hire_employee_foundation.sql (md5-identical to live)
--
-- ============================================================================================
-- APPENDIX B -- EXECUTE privileges observed live (proacl), relevant to the new-helper REVOKE/GRANT
-- ============================================================================================
--   admin.fn_effective_interface_privileges(bigint,bigint)    {postgres=X}                      internal helper, locked down
--   admin.fn_user_holds_admin_role(bigint)                    {postgres=X, service_role=X}      internal helper
--   admin.fn_has_interface_privilege_in_org(...)              {postgres, authenticated}
--   admin.fn_assign_access(...)                               {postgres, authenticated}
--   admin.fn_remove_access(...)                               {postgres, service_role, authenticated}
--   admin.fn_grant_application_admin_access_core(bigint,bigint)
--       {=X/postgres, postgres, service_role}   <-- PUBLIC EXECUTE. SECURITY DEFINER, no caller check.
--       Closed by 20260930230000 (in-body authorization + REVOKE); intentionally NOT re-opened by the
--       rollback.
--   wfo.fn_current_employee_id() / wfo.fn_link_employee_login(uuid,bigint)   {=X/postgres, ...}  PUBLIC EXECUTE
--       (pre-existing; both authorise internally and return/raise for a null auth.uid(); reported,
--       not changed).
--   admin.fn_grant_application_admin_access(bigint,bigint) / fn_provisioning_diagnostics(bigint)
--       {=X/postgres, ...}  PUBLIC EXECUTE (pre-existing; both call fn_is_confirmed_administrator()
--       first; reported, not changed).
--   default ACL, schema admin, functions: postgres grants EXECUTE to service_role.

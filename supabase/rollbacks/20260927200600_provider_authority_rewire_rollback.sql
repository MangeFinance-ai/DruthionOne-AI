-- ═══════════════════════════════════════════════════════════════════════════════
-- Rollback for 20260927200600_provider_authority_rewire.sql  (M-E)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS RESTORES
--   The six pre-M-E function bodies: authority goes back to comparing organization_code
--   against the literal 'DRUTHION_PLATFORM' in eight executable predicates. The bodies
--   below are the same text the forward migration was derived FROM, so the six
--   LINE-ENDING-NORMALISED definition hashes return to
--     fn_user_holds_admin_role              75966e155271
--     fn_is_confirmed_administrator_in_org  3645b247e490
--     fn_effective_interface_privileges     f3fceaf3ee9b
--     fn_platform_root_organization_picker  85dea086c435
--     fn_assign_access                      ac22a082938a
--     fn_is_valid_user_role_assignment      392d223053ff
--   — asserted, not assumed.
--
-- ⚠️ THIS RESTORES SQL LOGIC AND ACL SEMANTICS, NOT A BYTE REPRESENTATION, and the
--    distinction is deliberate. The live body of fn_effective_interface_privileges happens
--    to be stored with CRLF; this file is plain LF, so after a rollback that one body is
--    byte-different and semantically identical. Requiring the historical CRLF bytes to
--    survive a clipboard, a browser and the Supabase SQL Editor is a guarantee the
--    deployment path cannot honour — an earlier draft demanded it and failed its own
--    post-condition. Every comparison below normalises CRLF and bare CR to LF before
--    hashing, exactly as the forward migration and the probes do; raw and normalised
--    hashes are never mixed.
--
-- ⚠️ RUNNING THIS PUTS PLATFORM AUTHORITY BACK ON AN EDITABLE BUSINESS FIELD. After the
--    rollback, renaming one organization's code through the Organization Hub edit form
--    revokes every administrator's authority platform-wide, silently; and giving that code
--    to a different active root moves authority to it. That is the pre-M-E state, restored
--    exactly, and it is the reason M-E exists.
--
-- ⚠️ NO DROP, EXACTLY AS IN THE FORWARD MIGRATION. CREATE OR REPLACE preserves proacl;
--    DROP ... CASCADE would restore PUBLIC EXECUTE and silently delete dependent RLS
--    policies. PART 3 hashes every admin function ACL before and after and compares.
--
-- ⚠️ NOTHING ELSE IS TOUCHED. No table, no schema, no default privilege, no RLS policy, no
--    provider marker row, no hierarchy. The marker and admin.platform_provider survive a
--    rollback of M-E untouched — M-E never wrote them, so there is nothing to undo. If you
--    also need the marker gone, that is the M-A rollback, and it will now refuse while
--    these four functions consume the resolver.
--
-- Pairs with: supabase/migrations/20260927200600_provider_authority_rewire.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — Baseline. Everything compared in PART 3 is read here, before any change.
-- ═══════════════════════════════════════════════════════════════════════════════
create temporary table _me_targets (
  signature      text    not null,
  pre_hash       text    not null,
  post_hash      text    not null,
  occurrences    integer not null,   -- EXECUTABLE predicates, reviewed
  pre_volatility char(1) not null,   -- 's' stable / 'v' volatile, per function
  pre_pub        boolean not null,
  pre_anon       boolean not null,
  pre_auth       boolean not null,
  pre_svc        boolean not null,
  pre_auth_expl  boolean not null,
  pre_anon_expl  boolean not null,
  pre_svc_expl   boolean not null
) on commit drop;

insert into _me_targets
  (signature, pre_hash, post_hash, occurrences, pre_volatility,
   pre_pub, pre_anon, pre_auth, pre_svc, pre_auth_expl, pre_anon_expl, pre_svc_expl)
values
  ('admin.fn_user_holds_admin_role(bigint)',                                            '75966e155271',  'e891b78ef915',  1, 's',  false, false, false, true,  false, false, true),
  ('admin.fn_is_confirmed_administrator_in_org(bigint)',                                '3645b247e490',  '3d9e87eb9d59',  1, 's',  false, false, true,  true,  true,  false, true),
  ('admin.fn_effective_interface_privileges(bigint,bigint)',                            'f3fceaf3ee9b',  'ebc857a00a67',  2, 's',  false, false, false, false, false, false, false),
  ('admin.fn_platform_root_organization_picker()',                                      '85dea086c435',  '74cc08280e5a',  2, 's',  false, false, true,  true,  true,  false, true),
  ('admin.fn_assign_access(bigint[],bigint[],bigint)',                                  'ac22a082938a',  '2a2dc9342ca6',  1, 'v',  false, false, true,  false, true,  false, false),
  ('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)', '392d223053ff',  '0ce0f45debde',  1, 's',  false, false, true,  true,  true,  false, true)
;

-- ⚠️ THE WHOLE admin FUNCTION SURFACE, not just the four. PART 3 proves that nothing
--    outside the reviewed set moved — body, owner, security flag or ACL.
create temporary table _me_live on commit drop as
select p.oid                                             as fn_oid,
       p.oid::regprocedure::text                         as signature,
       p.proname                                         as proname,
       p.proowner::regrole::text                         as owner,
       p.prosecdef                                       as secdef,
       p.provolatile                                     as volatility,
       array_to_string(coalesce(p.proconfig, '{}'), ',') as config,
       -- ⚠️ CANONICAL HASH: LINE ENDINGS ARE NORMALISED BEFORE md5, EVERYWHERE THIS
       --    MIGRATION COMPARES A DEFINITION. These files are applied by pasting them into
       --    the Supabase SQL Editor, and a browser, clipboard or editor may rewrite CRLF
       --    to LF in transit even when Git preserved the repository bytes. A raw hash
       --    would then refuse a correct deployment for a reason that has nothing to do
       --    with SQL. CRLF→LF first, then any bare CR, so all three conventions collapse
       --    to one. Every substantive change to the body still changes this hash —
       --    only the end-of-line representation is ignored.
       left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12)
                                                         as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as raw_acl,
       -- ⚠️ RAW TEXT COUNT IS PROVENANCE, NOT SECURITY SCOPE. It counts comments and
       --    error messages too, which is how a 6-predicate rewire looked like 13
       --    "occurrences" on live and why the first P7 refused. Reported, never decisive.
       (length(p.prosrc) - length(replace(p.prosrc, 'DRUTHION_PLATFORM', '')))
         / length('DRUTHION_PLATFORM')                   as code_occurrences,
       -- ⚠️ THE SECURITY MEASUREMENT: EXECUTABLE PROVIDER PREDICATES. Comments are
       --    stripped first (/* */ then --), then only the predicate SHAPE counts —
       --    a column reference, an equality, and the literal. A mention inside an error
       --    string cannot match: in prosrc such a literal is escaped as
       --    ''DRUTHION_PLATFORM'', so the required "= '" never appears. Verified against
       --    every live shape, including the comment-only fn_sync_role_holders, which
       --    scores 0 here and is therefore not a rewire target.
       (select count(*) from regexp_matches(
          regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                         '--[^' || chr(10) || ']*', ' ', 'g'),
          '\morganization_code\M\s*=\s*''DRUTHION_PLATFORM''', 'g'))
                                                         as exec_predicates,
       -- ⚠️ prosrc, NOT pg_get_functiondef. The resolver's own CREATE header names the
       --    resolver, so scanning the full definition makes fn_provider_organization_id a
       --    consumer of itself and the "exactly four consumers" assertion can never pass.
       --    Comments are stripped first: a routine that merely mentions the resolver in a
       --    comment is not a caller — the same false-positive class the M-C probe hit.
       (regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                       '--[^' || chr(10) || ']*', ' ', 'g')
        ~ '\mfn_provider_organization_id\M')             as calls_resolver,
       has_function_privilege('public',        p.oid, 'EXECUTE') as pub_x,
       has_function_privilege('anon',          p.oid, 'EXECUTE') as anon_x,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_x,
       has_function_privilege('service_role',  p.oid, 'EXECUTE') as svc_x,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'authenticated'::regrole and a.privilege_type = 'EXECUTE') as auth_expl,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'anon'::regrole and a.privilege_type = 'EXECUTE')          as anon_expl,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'service_role'::regrole and a.privilege_type = 'EXECUTE')  as svc_expl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

create temporary table _me_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                            as policy_hash,
  (select count(*) from pg_policies)                                as policy_count,
  (select md5(coalesce(string_agg(
            d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text,
            E'\n' order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
     from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
    where n.nspname = 'admin')                                      as default_acl_hash,
  (select md5(coalesce(string_agg(
            n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''),
            E'\n' order by n.nspname, c.relname), ''))
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin' and c.relkind in ('r','v','m','p','f')) as table_acl_hash,
  (select md5(coalesce(string_agg(l.signature||'|'||l.raw_acl, E'\n' order by l.signature), ''))
     from _me_live l)                                               as fn_acl_hash,
  (select count(*) from _me_live)                                   as fn_count,
  (select count(*) from admin.platform_provider)                    as marker_rows,
  (select organization_id from admin.platform_provider)             as provider_org_id;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — Guards.
-- ═══════════════════════════════════════════════════════════════════════════════
do $guard$
declare v_bad text; v_n int;
begin
  -- R1 ── every reviewed routine still exists ----------------------------------
  select string_agg(t.signature, ', ' order by t.signature) into v_bad
  from _me_targets t where to_regprocedure(t.signature) is null;
  if v_bad is not null then
    raise exception 'GUARD R1 FAILED: these routines no longer exist: %. This rollback will not partially restore. Nothing was changed.', v_bad;
  end if;

  -- R2 ── M-E must actually be in effect ---------------------------------------
  -- ⚠️ REFUSE RATHER THAN NO-OP. Restoring on top of an unrecognised body would discard
  --    whatever a later change had made, and report success for it.
  select string_agg(l.signature || ' (' || l.def_hash || ' ≠ post-M-E ' || t.post_hash || ')',
                    '; ' order by l.signature) into v_bad
  from _me_targets t join _me_live l on l.signature = t.signature
  where l.def_hash <> t.post_hash;
  if v_bad is not null then
    raise exception 'GUARD R2 FAILED: these bodies are not the post-M-E ones: %. M-E is not in effect here, or something replaced a function afterwards. Nothing was changed.', v_bad;
  end if;

  -- R3 ── and no EXECUTABLE provider predicate remains --------------------------
  -- ⚠️ EXECUTABLE, NOT TEXTUAL, FOR THE SAME REASON P7 IS. After M-E the schema still
  --    contains DRUTHION_PLATFORM in comments and error messages — two in
  --    fn_assign_access, two in fn_is_valid_user_role_assignment, one in the untouched
  --    fn_sync_role_holders. A raw-text guard here refuses a correctly applied M-E and
  --    makes the rollback unusable. An earlier draft did exactly that.
  select coalesce(sum(l.exec_predicates), 0) into v_n from _me_live l;
  if v_n <> 0 then
    raise exception 'GUARD R3 FAILED: % executable provider predicate(s) already present in admin function bodies; M-E is not cleanly in effect. Nothing was changed.', v_n;
  end if;
  raise notice 'R3 provenance: % raw DRUTHION_PLATFORM text mention(s) remain in comments and error messages; none are executable predicates.',
               (select coalesce(sum(l.code_occurrences), 0) from _me_live l);

  select count(*) into v_n from _me_targets;
  raise notice 'Guards passed: % routine(s) to restore to their pre-M-E definitions.', v_n;
end $guard$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — The four replacements.
--
-- ⚠️ CREATE OR REPLACE ONLY. There is no DROP in this file, and there must never be one:
--    DROP ... CASCADE restores PUBLIC EXECUTE and takes dependent RLS policies with it.
--    Each body below is the reviewed pre-M-E text with the identity predicate swapped and
--    nothing else touched — same whitespace, same comments, same conjuncts.
-- ═══════════════════════════════════════════════════════════════════════════════

-- ── admin.fn_user_holds_admin_role(bigint) ───────────────────────────────
CREATE OR REPLACE FUNCTION admin.fn_user_holds_admin_role(p_user_id bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

    SELECT EXISTS (

        SELECT 1

        FROM admin.app_user au

        JOIN admin.user_role ur
          ON ur.user_id = au.user_id
         AND ur.status = true

        JOIN admin.role r
          ON r.role_id = ur.role_id
         AND r.role_code = 'ADMIN'
         AND r.organization_id IS NULL
         AND r.status = true

        JOIN admin.organization o
          ON o.organization_id = ur.organization_id
         AND o.organization_code = 'DRUTHION_PLATFORM'
         AND o.parent_organization_id IS NULL
         AND o.status = true

        WHERE au.user_id = p_user_id
          AND au.status = true
    );

$function$;

-- ── admin.fn_is_confirmed_administrator_in_org(bigint) ───────────────────
CREATE OR REPLACE FUNCTION admin.fn_is_confirmed_administrator_in_org(p_organization_id bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select
    admin.fn_is_confirmed_administrator()
    and exists (
      select 1 from admin.organization o
      where o.organization_id = p_organization_id
        and o.organization_code = 'DRUTHION_PLATFORM'
        and o.parent_organization_id is null
        and o.status = true
    );
$function$;

-- ── admin.fn_effective_interface_privileges(bigint,bigint) ───────────────
CREATE OR REPLACE FUNCTION admin.fn_effective_interface_privileges(p_user_id bigint, p_organization_id bigint)
 RETURNS TABLE(interface_id bigint, privilege_id bigint)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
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
    -- arm 3 -- the implicit Platform Root expansion, now ROOT interfaces only.
    select ai.interface_id, cp.privilege_id
    from admin.application_interface ai
    join admin.application a
      on a.application_id = ai.application_id
     and a.application_code = 'ROOT'
     and a.status = true
    cross join admin.privilege cp
    where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
      and ai.status = true
      and admin.fn_user_holds_admin_role(p_user_id)
      and exists (
        select 1 from admin.organization o
        where o.organization_id = p_organization_id
          and o.organization_code = 'DRUTHION_PLATFORM'
          and o.parent_organization_id is null
          and o.status = true
      )
  )
  select e.interface_id, e.privilege_id
  from effective e
  where
    -- Not the Platform-Root-in-the-control-plane shape: nothing is withheld.
    not (
      admin.fn_user_holds_admin_role(p_user_id)
      and exists (
        select 1 from admin.organization o
        where o.organization_id = p_organization_id
          and o.organization_code = 'DRUTHION_PLATFORM'
          and o.parent_organization_id is null
          and o.status = true
      )
    )
    -- Or it is that shape, and the interface belongs to the active ROOT application.
    or exists (
      select 1
      from admin.application_interface ai
      join admin.application a on a.application_id = ai.application_id
      where ai.interface_id = e.interface_id
        and a.application_code = 'ROOT'
        and a.status = true
    );
$function$;

-- ── admin.fn_platform_root_organization_picker() ─────────────────────────
CREATE OR REPLACE FUNCTION admin.fn_platform_root_organization_picker()
 RETURNS TABLE(organization_id bigint, organization_name character varying, organization_code character varying, logo_path text, logo_updated_at timestamp with time zone, status boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
  select o.organization_id, o.organization_name, o.organization_code, o.logo_path, o.logo_updated_at, o.status
  from admin.organization o
  where admin.fn_is_confirmed_administrator()
    and o.status = true
    and (
      (o.organization_code = 'DRUTHION_PLATFORM' and o.parent_organization_id is null)
      or o.parent_organization_id = (
        select r.organization_id from admin.organization r
        where r.organization_code = 'DRUTHION_PLATFORM' and r.parent_organization_id is null
      )
    )
  order by o.organization_name;
$function$;

-- ── admin.fn_assign_access(bigint[],bigint[],bigint) ─────────────────────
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
                      AND o.organization_code = 'DRUTHION_PLATFORM'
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

-- ── admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint) ─
CREATE OR REPLACE FUNCTION admin.fn_is_valid_user_role_assignment(p_user_id bigint, p_role_id bigint, p_organization_id bigint, p_application_id bigint, p_module_id bigint, p_interface_id bigint)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

    SELECT
        p_user_id         IS NOT NULL
        AND p_role_id         IS NOT NULL
        AND p_organization_id IS NOT NULL
        AND p_application_id  IS NOT NULL
        AND p_module_id       IS NOT NULL
        AND p_interface_id    IS NOT NULL

        -- -------------------------------------------------------------
        -- User must be active.
        -- -------------------------------------------------------------

        AND EXISTS (
            SELECT 1
            FROM admin.app_user au
            WHERE au.user_id = p_user_id
              AND au.status = true
        )

        -- -------------------------------------------------------------
        -- Role must be active.
        -- -------------------------------------------------------------

        AND EXISTS (
            SELECT 1
            FROM admin.role r
            WHERE r.role_id = p_role_id
              AND r.status = true
        )

        -- -------------------------------------------------------------
        -- Interface must actually belong to supplied
        -- application + module.
        -- -------------------------------------------------------------

        AND EXISTS (
            SELECT 1

            FROM admin.application_interface ai

            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id = ai.application_id
             AND am.status = true

            JOIN admin.application a
              ON a.application_id = ai.application_id
             AND a.status = true

            WHERE ai.interface_id = p_interface_id
              AND ai.module_id = p_module_id
              AND ai.application_id = p_application_id
              AND ai.status = true
        )

        AND (

            -- =========================================================
            -- GLOBAL ADMIN ANCHOR EXCEPTION
            --
            -- ADMIN is represented by one physical user_role row.
            -- It must be anchored to DRUTHION_PLATFORM.
            --
            -- ⚠️ AND, AS OF 20260926160000, TO THE ROOT APPLICATION.
            --    The two conditions at the end of this branch are the only
            --    change this migration makes to the function. Without them
            --    the anchor says nothing about which application or
            --    interface the row names, so
            --        Platform Root / DRUTHION_PLATFORM / MFIN / MFIN_* / ADMIN
            --    is a VALID assignment, and arm 1 of
            --    fn_effective_interface_privileges would then make that MFIN
            --    privilege effective. Found in security review.
            -- =========================================================

            (
                EXISTS (
                    SELECT 1
                    FROM admin.role r
                    WHERE r.role_id = p_role_id
                      AND r.role_code = 'ADMIN'
                      AND r.organization_id IS NULL
                      AND r.status = true
                )

                AND EXISTS (
                    SELECT 1
                    FROM admin.organization o
                    WHERE o.organization_id = p_organization_id
                      AND o.organization_code = 'DRUTHION_PLATFORM'
                      AND o.parent_organization_id IS NULL
                      AND o.status = true
                )

                -- ⚠️ ADDED BY 20260926160000 -- the application must be ROOT.
                AND EXISTS (
                    SELECT 1
                    FROM admin.application a
                    WHERE a.application_id = p_application_id
                      AND a.application_code = 'ROOT'
                      AND a.status = true
                )

                -- ⚠️ ADDED BY 20260926160000 -- and the interface must belong to it.
                --    Checked independently of p_application_id rather than trusting the
                --    pair: the shape check above already ties interface to application,
                --    but this branch is the security boundary and should not depend on
                --    a predicate several conditions away staying true.
                AND EXISTS (
                    SELECT 1
                    FROM admin.application_interface ai
                    JOIN admin.application a
                      ON a.application_id = ai.application_id
                     AND a.application_code = 'ROOT'
                     AND a.status = true
                    WHERE ai.interface_id = p_interface_id
                      AND ai.status = true
                )
            )

            OR

            -- =========================================================
            -- ORDINARY ORGANIZATION-SCOPED ASSIGNMENT
            --
            -- ⚠️ NOT TOUCHED BY 20260926160000. Every condition below is the
            --    live text, verbatim. Note that the user_organization
            --    membership check lives HERE, inside this branch -- it is not
            --    a shared precondition, so the ADMIN anchor above does not
            --    require membership. An earlier draft of this migration
            --    hoisted it and would have changed live behaviour.
            -- =========================================================

            (

                -- User must explicitly belong to organization.
                EXISTS (
                    SELECT 1
                    FROM admin.user_organization uo
                    WHERE uo.user_id = p_user_id
                      AND uo.organization_id = p_organization_id
                      AND uo.status = true
                )

                -- Role must be enabled for organization.
                AND EXISTS (
                    SELECT 1
                    FROM admin.organization_role oro
                    WHERE oro.organization_id = p_organization_id
                      AND oro.role_id = p_role_id
                      AND oro.status = true
                )

                -- Application must be provisioned.
                AND EXISTS (
                    SELECT 1
                    FROM admin.organization_application oa
                    WHERE oa.organization_id = p_organization_id
                      AND oa.application_id = p_application_id
                      AND oa.status = true
                )

                -- Role must be authorized for application.
                AND EXISTS (
                    SELECT 1
                    FROM admin.role_application ra
                    WHERE ra.role_id = p_role_id
                      AND ra.application_id = p_application_id
                      AND ra.status = true
                )

                -- Role must actually contain this interface.
                AND EXISTS (
                    SELECT 1
                    FROM admin.role_interface_privilege rip
                    WHERE rip.role_id = p_role_id
                      AND rip.interface_id = p_interface_id
                      AND rip.status = true
                      AND rip.effect = 'ALLOW'
                )

                -- Ordinary org assignments may NEVER use ADMIN.
                AND NOT EXISTS (
                    SELECT 1
                    FROM admin.role r
                    WHERE r.role_id = p_role_id
                      AND r.role_code = 'ADMIN'
                )
            )
        );

$function$;


-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — Closing assertions.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare v_pre record; v_bad text; v_n int;
begin
  create temporary table _me_rb_post on commit drop as
  select p.oid::regprocedure::text                         as signature,
         p.proowner::regrole::text                         as owner,
         p.prosecdef                                       as secdef,
         p.provolatile                                     as volatility,
         array_to_string(coalesce(p.proconfig, '{}'), ',') as config,
         left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 12)
                                                           as def_hash,
         coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as raw_acl,
         (length(p.prosrc) - length(replace(p.prosrc, 'DRUTHION_PLATFORM', '')))
           / length('DRUTHION_PLATFORM')                   as code_occurrences,
         (select count(*) from regexp_matches(
            regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                           '--[^' || chr(10) || ']*', ' ', 'g'),
            '\morganization_code\M\s*=\s*''DRUTHION_PLATFORM''', 'g'))
                                                           as exec_predicates,
         (regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                         '--[^' || chr(10) || ']*', ' ', 'g')
          ~ '\mfn_provider_organization_id\M')             as calls_resolver
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f';

  -- 3.1 ── the exact pre-M-E hashes are back -----------------------------------
  select string_agg(o.signature || ' (' || o.def_hash || ' ≠ pre-M-E ' || t.pre_hash || ')',
                    '; ' order by o.signature) into v_bad
  from _me_targets t join _me_rb_post o on o.signature = t.signature
  where o.def_hash <> t.pre_hash;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: restored bodies do not match the pre-M-E definitions: %', v_bad;
  end if;

  -- 3.2 ── six occurrences back, in the reviewed distribution ------------------
  select coalesce(sum(o.exec_predicates), 0) into v_n from _me_rb_post o;
  if v_n <> 8 then
    raise exception 'POST-CONDITION FAILED: % executable provider predicate(s) after rollback; exactly 8 are the pre-M-E state.', v_n;
  end if;
  select string_agg(o.signature || '=' || o.exec_predicates, ', ' order by o.signature) into v_bad
  from _me_targets t join _me_rb_post o on o.signature = t.signature
  where o.exec_predicates <> t.occurrences;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: occurrence distribution is not the pre-M-E one: %', v_bad;
  end if;

  -- 3.3 ── nothing consumes the resolver any more ------------------------------
  -- ⚠️ THIS IS WHAT RE-ENABLES THE M-A ROLLBACK. While any routine calls the resolver,
  --    M-A's rollback refuses; once M-E is undone, that refusal must lift.
  select string_agg(o.signature, ', ' order by o.signature) into v_bad
  from _me_rb_post o where o.calls_resolver;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: these routines still consume fn_provider_organization_id after rollback: %', v_bad;
  end if;

  -- 3.4 ── shape and ACLs unchanged ---------------------------------------------
  select string_agg(o.signature, ', ' order by o.signature) into v_bad
  from _me_live l join _me_rb_post o on o.signature = l.signature
  where o.owner <> l.owner or o.secdef is distinct from l.secdef
     or o.volatility <> l.volatility or o.config <> l.config;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: owner, SECURITY DEFINER, volatility or search_path changed on: %', v_bad;
  end if;
  select * into v_pre from _me_surface;
  if (select md5(coalesce(string_agg(o.signature||'|'||o.raw_acl, E'\n' order by o.signature), ''))
        from _me_rb_post o) <> v_pre.fn_acl_hash then
    select string_agg(l.signature || ' (' || l.raw_acl || ' → ' || o.raw_acl || ')', '; ' order by l.signature)
      into v_bad
    from _me_live l join _me_rb_post o on o.signature = l.signature
    where l.raw_acl <> o.raw_acl;
    raise exception 'POST-CONDITION FAILED: a function ACL in admin changed during rollback: %', coalesce(v_bad, '(set membership changed)');
  end if;

  -- 3.5 ── policies, default privileges, table grants, population, marker ------
  if (select count(*) from _me_rb_post) <> v_pre.fn_count then
    raise exception 'POST-CONDITION FAILED: the number of functions in admin changed (% → %).',
                    v_pre.fn_count, (select count(*) from _me_rb_post);
  end if;
  if (select count(*) from pg_policies) <> v_pre.policy_count then
    raise exception 'POST-CONDITION FAILED: the number of RLS policies changed (% → %).',
                    v_pre.policy_count, (select count(*) from pg_policies);
  end if;
  if (select md5(coalesce(string_agg(
               p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
               array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
               E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy changed.';
  end if;
  if (select md5(coalesce(string_agg(
               d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text,
               E'\n' order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
        from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
       where n.nspname = 'admin') <> v_pre.default_acl_hash then
    raise exception 'POST-CONDITION FAILED: ALTER DEFAULT PRIVILEGES changed.';
  end if;
  if (select md5(coalesce(string_agg(
               n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''),
               E'\n' order by n.nspname, c.relname), ''))
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'admin' and c.relkind in ('r','v','m','p','f')) <> v_pre.table_acl_hash then
    raise exception 'POST-CONDITION FAILED: a table or view grant in admin changed.';
  end if;
  if (select count(*) from admin.platform_provider) <> v_pre.marker_rows
     or (select organization_id from admin.platform_provider) is distinct from v_pre.provider_org_id then
    raise exception 'POST-CONDITION FAILED: the provider marker changed. This rollback never writes it.';
  end if;

  raise warning 'M-E rolled back. Platform authority is once again anchored to the editable business code organization_code = ''DRUTHION_PLATFORM'' in six places. Renaming that organization now revokes every administrator''s authority platform-wide, and giving the code to another active root moves authority to it. That is the pre-M-E state, restored exactly.';
end $post$;

commit;

notify pgrst, 'reload schema';

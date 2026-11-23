-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — D1-2  onboarding provisions applications before the role (20260927201000)
--
-- READ-ONLY. It performs REAL SIGNUPS — calling the live
-- admin.fn_complete_organization_onboarding — inside one transaction that ends in
-- ROLLBACK. Check 30 proves nothing persisted.
--
-- ⚠️ IT NEEDS A SESSION IDENTITY, NOT AN ADMINISTRATOR ONE. Onboarding is a
--    self-service path: the caller is an ordinary authenticated user who does not yet
--    belong to an organization. Check 1 asserts exactly that, because a caller who
--    already has an organization would be refused at the door and every structural
--    check below would then be measuring the wrong rejection.
--
--   set test.uid = '<auth uid of an active app_user with organization_id NULL>';
--   \i supabase/probes/onboarding_canonical_parent_verify.sql
--
-- On Supabase, auth.uid() comes from the JWT; run this with a session whose
-- auth.uid() resolves to such a user — the same authenticated-test-caller setup the
-- D1-1 probe uses.
--
-- ⚠️ CHECKS 7-9 ARE THE POINT OF THIS PROBE, AND CHECKS 10-26 EXIST ONLY BECAUSE THE
--    SIGNUP NOW COMPLETES. Before D1-2 this probe could not get past the signup call
--    at all: trg_protect_role_scope raised "Application % is not provisioned to
--    organization %" because onboarding created the organization-scoped role three
--    statements before it provisioned the applications.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
-- ═══════════════════════════════════════════════════════════════════════════════
-- SUPABASE SQL EDITOR AUTH SIMULATION
--
-- Select an ordinary active signup user that has not joined an organization yet.
-- Keep the DB role as postgres. Only JWT claims are simulated.
-- Everything is transaction-local and disappears at final ROLLBACK.
-- ═══════════════════════════════════════════════════════════════════════════════

DO $$
DECLARE
    v_auth_uid uuid;
    v_user_id  bigint;
BEGIN
    SELECT
        a.auth_user_id,
        a.user_id
    INTO
        v_auth_uid,
        v_user_id
    FROM admin.app_user a
    WHERE a.status = true
      AND a.organization_id IS NULL
      AND a.auth_user_id IS NOT NULL
      AND NOT EXISTS (
          SELECT 1
          FROM admin.user_organization uo
          WHERE uo.user_id = a.user_id
      )
    ORDER BY a.user_id
    LIMIT 1;

    IF v_auth_uid IS NULL THEN
        RAISE EXCEPTION
            'D1-2 PROBE SETUP FAILED: no active unassigned app_user with an auth_user_id was found.';
    END IF;

    PERFORM set_config(
        'request.jwt.claim.sub',
        v_auth_uid::text,
        true
    );

    PERFORM set_config(
        'request.jwt.claim.role',
        'authenticated',
        true
    );

    -- The local PG17 fixture resolves auth.uid() from test.uid rather than from the
    -- JWT claim GUCs. Setting both conventions lets this one file run unchanged in
    -- the Supabase SQL editor and in the fixture; on Supabase test.uid is unread.
    PERFORM set_config(
        'test.uid',
        v_auth_uid::text,
        true
    );

    IF auth.uid() IS DISTINCT FROM v_auth_uid THEN
        RAISE EXCEPTION
            'D1-2 PROBE SETUP FAILED: auth.uid() is %, expected %.',
            auth.uid(),
            v_auth_uid;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM admin.app_user a
        WHERE a.user_id = v_user_id
          AND a.status = true
          AND a.organization_id IS NULL
    ) THEN
        RAISE EXCEPTION
            'D1-2 PROBE SETUP FAILED: selected caller is not an active unassigned app_user.';
    END IF;

    RAISE NOTICE
        'D1-2 probe caller: user_id %, auth_user_id %',
        v_user_id,
        v_auth_uid;
END
$$;
create temp table _d1_probe (seq int, name text, expected text, actual text) on commit drop;

create or replace function pg_temp._d1_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

do $$
declare
  v_sig       text := 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])';
  v_prim      text := 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)';
  v_provider  bigint;
  v_user      bigint;
  v_apps      bigint[];
  v_r         jsonb;
  v_org       bigint;
  v_role      bigint;
  v_before    bigint;
  v_body      text;
  v_txt       text;   -- sentinel for the atomicity sub-block ONLY
  v_hash      text;   -- hash reporting; kept separate so it cannot leak into v_txt
  v_n         integer;
begin
  v_provider := admin.fn_provider_organization_id();

  select a.user_id into v_user from admin.app_user a
   where a.auth_user_id = auth.uid() and a.status = true;

  insert into _d1_probe values (1, 'Caller is an active app_user with no organization yet (the only caller onboarding accepts)',
    'yes', case when v_user is null then 'NO — auth.uid() does not resolve to an active app_user'
                when (select organization_id from admin.app_user where user_id = v_user) is not null
                  then 'NO — this account already belongs to an organization'
                else 'yes' end);

  -- ── 2-6. STATIC POSTURE ──────────────────────────────────────────────────
  insert into _d1_probe values (2, 'Onboarding function is the reviewed post-D1-2 body',
    'ddd7e8f5f322',
    coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT'));

  insert into _d1_probe values (3, 'It is still SECURITY DEFINER owned by postgres (what makes the nested call legal)',
    'yes', coalesce((select case when p.prosecdef and pg_get_userbyid(p.proowner) = 'postgres' then 'yes' else 'NO' end
                     from pg_proc p where p.oid = to_regprocedure(v_sig)), 'ABSENT'));

  insert into _d1_probe values (4, 'It is still reachable by the client roles that call it',
    'authenticated yes / service_role yes',
    'authenticated ' || case when has_function_privilege('authenticated', v_sig, 'EXECUTE') then 'yes' else 'NO' end
      || ' / service_role ' || case when has_function_privilege('service_role', v_sig, 'EXECUTE') then 'yes' else 'NO' end);

  -- ⚠️ THE WHOLE PRIVILEGE ARGUMENT IN ONE CHECK. The client roles call onboarding;
  --    onboarding calls the primitive as its definer. Neither role may reach the
  --    primitive directly, and this migration must not have changed that.
  insert into _d1_probe values (5, 'The D2 creation primitive is STILL closed to every client role',
    'closed', case when to_regprocedure(v_prim) is null then 'ABSENT'
                   when has_function_privilege('public', v_prim, 'EXECUTE')
                     or has_function_privilege('anon', v_prim, 'EXECUTE')
                     or has_function_privilege('authenticated', v_prim, 'EXECUTE')
                     or has_function_privilege('service_role', v_prim, 'EXECUTE')
                   then 'OPEN to a client role' else 'closed' end);

  select regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure(v_sig)), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
    into v_body;
  insert into _d1_probe values (6, 'The body has no direct organization INSERT, no v_display_order, and does call the primitive',
    'clean',
    case when v_body ~* 'insert\s+into\s+admin\.organization\s*\(' then 'STILL INSERTS admin.organization DIRECTLY'
         when v_body ~ '\mv_display_order\M'                        then 'v_display_order STILL PRESENT'
         when v_body !~ '\mfn_create_tenant_organization\M'         then 'DOES NOT CALL THE PRIMITIVE'
         else 'clean' end);

  -- ⚠️ THE FIX ITSELF, READ OUT OF THE CATALOG — the FULL order, not just the one pair
  --    that was wrong. A move that dragged a neighbour along with it would otherwise pass.
  insert into _d1_probe values (7, 'THE FIX: applications are provisioned BEFORE the role, and the whole write order is the reviewed one',
    'canonical order',
    case when position('insert into admin.organization_application' in v_body) > position('insert into admin.role ' in v_body)
           then 'organization_application STILL AFTER the role INSERT'
         when not (position('admin.fn_create_tenant_organization' in v_body) < position('update admin.app_user set organization_id' in v_body)
               and position('update admin.app_user set organization_id' in v_body) < position('insert into admin.user_organization' in v_body)
               and position('insert into admin.user_organization' in v_body) < position('insert into admin.organization_application' in v_body)
               and position('insert into admin.organization_application' in v_body) < position('insert into admin.role ' in v_body)
               and position('insert into admin.role ' in v_body) < position('insert into admin.organization_role' in v_body)
               and position('insert into admin.organization_role' in v_body) < position('insert into admin.role_application' in v_body)
               and position('insert into admin.role_application' in v_body) < position('insert into admin.role_interface_privilege' in v_body)
               and position('insert into admin.role_interface_privilege' in v_body) < position('insert into admin.user_role' in v_body))
           then 'ORDER IS NOT THE REVIEWED ONE'
         else 'canonical order' end);

  -- ⚠️ MOVED, NOT DUPLICATED. A second provisioning implementation would satisfy the
  --    ordering check above and quietly double-write organization_application.
  insert into _d1_probe values (8, 'Exactly ONE organization_application INSERT — the block was relocated, not reimplemented',
    '1', (select count(*)::text from regexp_matches(v_body, 'insert into admin\.organization_application', 'g')));

  -- ⚠️ THE INVARIANT IS UNTOUCHED — which is the whole reason the ORDER moved instead.
  insert into _d1_probe values (9, 'fn_protect_role_scope intact: guards admin.role BEFORE INSERT, enabled, still reads organization_application, closed to client roles',
    'intact',
    case when to_regprocedure('admin.fn_protect_role_scope()') is null then 'FUNCTION ABSENT'
         when not exists (select 1 from pg_trigger t
                          join pg_class c on c.oid = t.tgrelid
                          join pg_namespace n on n.oid = c.relnamespace
                          where n.nspname = 'admin' and c.relname = 'role' and not t.tgisinternal
                            and t.tgfoid = to_regprocedure('admin.fn_protect_role_scope()')
                            and (t.tgtype & 4) <> 0 and (t.tgtype & 2) <> 0 and t.tgenabled = 'O')
           then 'NO ENABLED BEFORE-INSERT TRIGGER ON admin.role'
         when regexp_replace(regexp_replace(pg_get_functiondef(to_regprocedure('admin.fn_protect_role_scope()')), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g') !~ '\morganization_application\M'
           then 'NO LONGER READS organization_application'
         when has_function_privilege('public', 'admin.fn_protect_role_scope()', 'EXECUTE')
           or has_function_privilege('anon', 'admin.fn_protect_role_scope()', 'EXECUTE')
           or has_function_privilege('authenticated', 'admin.fn_protect_role_scope()', 'EXECUTE')
           then 'EXECUTABLE BY A CLIENT ROLE'
         else 'intact' end);

  -- ── 7-20. A REAL SIGNUP ──────────────────────────────────────────────────
  select array_agg(a.application_id order by a.application_id) into v_apps
  from (select application_id from admin.application where status = true order by application_id limit 2) a;

  select count(*) into v_n from admin.organization;
  v_before := v_n;

  v_r    := admin.fn_complete_organization_onboarding(
              '  d1probe01  ', '  D1 Probe Company  ', 'OPERATING_ENTITY',
              1, 1, 1, '  America/New_York  ', ' usd ', ' $ ', v_apps);
  v_org  := (v_r->>'organization_id')::bigint;
  v_role := (v_r->>'role_id')::bigint;

  insert into _d1_probe values (10, 'The organization signup creates is a direct child of the provider',
    'parent = ' || v_provider,
    'parent = ' || coalesce((select coalesce(o.parent_organization_id::text, 'NULL') from admin.organization o where o.organization_id = v_org), 'ROW MISSING'));

  insert into _d1_probe values (11, 'It resolves as its own tenant root (it is inside the canonical hierarchy)',
    'tenant root = ' || v_org, 'tenant root = ' || coalesce(admin.fn_tenant_root_organization_id(v_org)::text, 'NULL'));

  insert into _d1_probe values (12, 'It is NOT a non-provider root (the defect D1-1 removed, still gone)',
    'not a root', case when (select parent_organization_id from admin.organization where organization_id = v_org) is null
                       then 'STILL A NON-PROVIDER ROOT' else 'not a root' end);

  insert into _d1_probe values (13, 'display_order is the next position among provider children, not a global counter',
    'next sibling position',
    case when (select display_order from admin.organization where organization_id = v_org)
            = (select coalesce(max(o.display_order), 0) from admin.organization o
                where o.parent_organization_id = v_provider and o.organization_id <> v_org) + 1
         then 'next sibling position'
         else 'display_order ' || (select display_order::text from admin.organization where organization_id = v_org) end);

  insert into _d1_probe values (14, 'Code, name, time zone and currency are normalised exactly as before',
    'D1PROBE01 / D1 Probe Company / America/New_York / usd / $',
    (select o.organization_code || ' / ' || o.organization_name || ' / ' || coalesce(o.time_zone, 'NULL')
              || ' / ' || coalesce(o.currency_code, 'NULL') || ' / ' || coalesce(o.currency_symbol, 'NULL')
       from admin.organization o where o.organization_id = v_org));

  insert into _d1_probe values (15, 'The organization is active',
    'true', (select o.status::text from admin.organization o where o.organization_id = v_org));

  insert into _d1_probe values (16, 'Exactly ONE organization row was created',
    '1 new', ((select count(*) from admin.organization) - v_before)::text || ' new');

  -- ── D1-owned provisioning: every one of these must be untouched ──────────
  insert into _d1_probe values (17, 'app_user.organization_id now points at the new organization',
    v_org::text, coalesce((select a.organization_id::text from admin.app_user a where a.user_id = v_user), 'NULL'));

  insert into _d1_probe values (18, 'user_organization membership created, is_primary and active',
    '1 row, primary, active',
    coalesce((select count(*)::text || ' row, ' || case when bool_and(uo.is_primary) then 'primary' else 'NOT PRIMARY' end
                     || ', ' || case when bool_and(uo.status) then 'active' else 'INACTIVE' end
              from admin.user_organization uo where uo.user_id = v_user and uo.organization_id = v_org), '0 rows'));

  insert into _d1_probe values (19, 'An organization-scoped role was created, never the global ADMIN role_code',
    'D1PROBE01_ADMIN scoped to ' || v_org,
    coalesce((select r.role_code || ' scoped to ' || coalesce(r.organization_id::text, 'GLOBAL (organization_id NULL)')
              from admin.role r where r.role_id = v_role), 'ROLE MISSING'));

  insert into _d1_probe values (20, 'organization_role links the role to the organization',
    '1 row', (select count(*)::text || ' row' from admin.organization_role orl where orl.organization_id = v_org and orl.role_id = v_role));

  insert into _d1_probe values (21, 'Every selected application is provisioned to the organization',
    array_length(v_apps, 1)::text || ' row(s)',
    (select count(*)::text || ' row(s)' from admin.organization_application oa where oa.organization_id = v_org));

  insert into _d1_probe values (22, 'The FIRST selected application is the default (array order is the only signal)',
    'default = ' || v_apps[1]::text,
    'default = ' || coalesce((select string_agg(oa.application_id::text, ',' order by oa.application_id)
                              from admin.organization_application oa where oa.organization_id = v_org and oa.is_default), 'NONE'));

  insert into _d1_probe values (23, 'role_application associates the role with every selected application',
    array_length(v_apps, 1)::text || ' row(s)',
    (select count(*)::text || ' row(s)' from admin.role_application ra where ra.role_id = v_role));

  insert into _d1_probe values (24, 'role_interface_privilege grants FULL_ACCESS/ALLOW on every active interface of those applications',
    (select count(*)::text || ' row(s)' from admin.application_interface ai where ai.application_id = any(v_apps) and ai.status = true),
    (select count(*)::text || ' row(s)' from admin.role_interface_privilege rip
      join admin.privilege pv on pv.privilege_id = rip.privilege_id
     where rip.role_id = v_role and rip.effect = 'ALLOW' and rip.status = true and pv.privilege_code = 'FULL_ACCESS'));

  insert into _d1_probe values (25, 'user_role holder-cache rows written for the same interfaces',
    (select count(*)::text || ' row(s)' from admin.application_interface ai where ai.application_id = any(v_apps) and ai.status = true),
    (select count(*)::text || ' row(s)' from admin.user_role ur where ur.user_id = v_user and ur.organization_id = v_org));

  insert into _d1_probe values (26, 'The returned payload still carries all four keys',
    'default_application_id, default_application_route, organization_id, role_id',
    (select string_agg(k, ', ' order by k) from jsonb_object_keys(v_r) k));

  -- ── 24-27. THE GUARDS THAT MUST STILL REFUSE ─────────────────────────────
  insert into _d1_probe values (27, 'A second signup by the same account is refused (it now belongs to an organization)',
    'rejects: already belongs to an organization',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE02'',''Second Company'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[1]::bigint[])'));

  -- ⚠️ THE CALLER IS RELEASED HERE, BETWEEN 24 AND 25, AND THE ORDER IS THE POINT.
  --    The "already belongs to an organization" rule is the FIRST thing onboarding
  --    checks, so while it applies it answers every subsequent call — and checks
  --    25-28 would each report a rejection that has nothing to do with the rule they
  --    name. Check 24 needs it in force; the rest need it gone. (This probe caught
  --    exactly that on its first run: check 25 "passed" a duplicate-code test with
  --    the membership message, which is why every expectation here matches on the
  --    rejection TEXT rather than on the fact of a rejection.)
  update admin.app_user set organization_id = null where user_id = v_user;

  insert into _d1_probe values (28, 'A duplicate organization code is refused',
    'rejects: already in use',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE01'',''Duplicate'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[1]::bigint[])'));

  insert into _d1_probe values (29, 'A missing organization code is refused',
    'rejects: Organization code is required',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''  '',''Nameless'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[1]::bigint[])'));

  insert into _d1_probe values (30, 'Selecting no application is refused',
    'rejects: Select at least one application',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE03'',''No Apps'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[]::bigint[])'));

  insert into _d1_probe values (31, 'An invalid application id is refused',
    'rejects: One or more selected applications are invalid',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE04'',''Bad Apps'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[987654321]::bigint[])'));

  -- ── 29. ATOMICITY, PROVEN BY FORCING A FAILURE AFTER CREATION ────────────
  -- ⚠️ THIS IS THE CHECK THAT MATTERS MOST FOR A NESTED SECURITY DEFINER CALL. The
  --    organization is created by a DIFFERENT function; if that ran in its own
  --    transaction, a later failure inside onboarding would leave the organization
  --    behind as an orphaned shell with no owner, no role and no membership. The
  --    sub-block below creates one and then raises, and the count afterwards is what
  --    proves the primitive's write rolled back with its caller.
  -- ⚠️ v_txt IS THE SENTINEL FOR THIS BLOCK AND NOTHING ELSE, AND IT IS CLEARED FIRST.
  --    It stays NULL unless the sub-block raises something other than the forced
  --    rollback. A value left in it by an earlier check would be reported here as a
  --    probe error and mask the real row count — which is exactly what happened once.

  delete from admin.user_organization
  where user_id = v_user
  and organization_id = v_org;

  update admin.app_user
  set organization_id = null
  where user_id = v_user;
  v_txt := null;
  select count(*) into v_n from admin.organization;
  begin
    perform admin.fn_complete_organization_onboarding(
              'D1PROBE05', 'Atomicity Check', 'OPERATING_ENTITY',
              1, 1, 1, null, null, null, v_apps);
    raise exception 'd1_probe_force_rollback';
  exception when others then
    if sqlerrm <> 'd1_probe_force_rollback' then
      v_txt := 'PROBE ERROR: ' || sqlerrm;
    end if;
  end;
  insert into _d1_probe values (32, 'Atomicity: a failure after the nested creation call rolls the organization back too',
    '0 rows survived', coalesce(v_txt, ((select count(*) from admin.organization) - v_n)::text || ' rows survived'));

  -- ── 30-33. BOUNDARIES AND PROVENANCE ─────────────────────────────────────
  insert into _d1_probe values (33, 'The D2 objects this depends on are untouched',
    '0 moved',
    coalesce((select string_agg(e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT'), '; ' order by e.sig)
              from (values (v_prim, '8f7848141f6e'),
                           ('admin.fn_protect_organization_hierarchy()', '7bf95f66229e'),
                           ('admin.fn_tenant_root_organization_id(bigint)', 'c18594894495')) e(sig, h)
              where to_regprocedure(e.sig) is null
                 or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h), '0 moved'));

  insert into _d1_probe values (34, 'No function in admin is PUBLIC-executable (the M-D posture is intact)',
    '0', (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE')));

  insert into _d1_probe values (36, 'Non-provider root organizations outstanding',
    '0', (select count(*)::text from admin.organization o
           where o.parent_organization_id is null and o.organization_id is distinct from v_provider));

  -- ⚠️ THE ROW-LEVEL FORM OF THE INVARIANT. Checks 7-9 prove the ORDER; this proves
  --    the RESULT — the pair the trigger validates actually exists for the role that
  --    was created, which is the condition the live failure said was missing.
  insert into _d1_probe values (35, 'The created role''s (organization_id, application_id) pair IS provisioned and active',
    'provisioned',
    coalesce((select case when exists (select 1 from admin.organization_application oa
                                        where oa.organization_id = r.organization_id
                                          and oa.application_id = r.application_id
                                          and oa.status = true)
                          then 'provisioned' else 'NOT PROVISIONED — the invariant the reorder serves is not satisfied' end
              from admin.role r where r.role_id = v_role), 'ROLE MISSING'));

  insert into _d1_probe values (37, 'Counterfactual: this session CAN read admin.organization (checks 10-16 are not silently empty)',
    'true', (select (count(*) > 0)::text from admin.organization));
end $$;

select p.seq,
       case when p.actual = p.expected then 'PASS'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _d1_probe p order by p.seq;

-- ⚠️ EVERY ROW THIS PROBE WROTE — organizations, memberships, roles, grants — is
--    discarded here. It is a read-only probe that happens to exercise write paths.
rollback;

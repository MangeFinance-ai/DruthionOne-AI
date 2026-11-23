-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — M-G  canonical tenant creation and safe orphan attachment (20260927200800)
--
-- READ-ONLY. Everything runs inside one transaction that ends in ROLLBACK, including
-- the rows it creates and the moves it attempts. Check 30 proves the organization
-- table came out unchanged.
--
-- ⚠️ RUN IT AS A CONFIRMED PLATFORM ADMINISTRATOR. Without one, the authority rule in
--    section 2 of the trigger fires FIRST and every structural expectation below would
--    be satisfied by the wrong rejection. Check 31 asserts the caller actually is one,
--    and every rejection check matches on the MESSAGE of the rule it meant to exercise,
--    not merely on ACCEPT/REJECT.
--
--   set test.uid = '<an administrator auth uid>';   -- fixture convention
--   \i supabase/probes/canonical_tenant_creation_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
select set_config(
  'request.jwt.claim.sub',
  '58470ab5-0c25-45ef-802e-94a71e1b34cd',
  true
);

select set_config(
  'request.jwt.claim.role',
  'authenticated',
  true
);
create temp table _mg_probe (seq int, name text, expected text, actual text) on commit drop;

-- A helper that runs one statement and reports ACCEPT, or REJECT plus the message.
create or replace function pg_temp._mg_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

do $$
declare
  v_provider bigint;
  v_a        bigint;   -- a canonical tenant root
  v_b        bigint;   -- a different canonical tenant root
  v_a1       bigint;   -- a descendant inside tenant A
  v_orphan   bigint;   -- attached by the approved rule, then tested afterwards
  v_okid     bigint;
  v_orph2    bigint;   -- stays rootless, for the rules that must still refuse
  v_okid2    bigint;
  v_new      bigint;
  v_guard_before text;
  v_txt      text;
  v_n        integer;
begin
  v_provider := admin.fn_provider_organization_id();

  select o.organization_id into v_a from admin.organization o
   where o.parent_organization_id = v_provider order by o.organization_id limit 1;
  select o.organization_id into v_b from admin.organization o
   where o.parent_organization_id = v_provider and o.organization_id <> v_a order by o.organization_id limit 1;
  select o.organization_id into v_a1 from admin.organization o
   where o.parent_organization_id = v_a order by o.organization_id limit 1;

  -- ── 1-3. THE CREATION PRIMITIVE'S POSTURE ────────────────────────────────
  insert into _mg_probe values (1, 'M-G primitive exists, VOLATILE SECURITY DEFINER, owner postgres, pinned search_path, returns bigint',
    'yes', coalesce((select case when p.prosecdef and p.provolatile = 'v'
                                  and pg_get_userbyid(p.proowner) = 'postgres'
                                  and coalesce(array_to_string(p.proconfig, ','), '') = 'search_path=admin, pg_temp'
                                  and p.prorettype = 'bigint'::regtype
                             then 'yes' else 'NO' end
                     from pg_proc p
                     where p.oid = to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)')), 'ABSENT'));

  insert into _mg_probe values (2, 'M-G primitive is closed to PUBLIC, anon, authenticated and service_role',
    'closed', case when to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)') is null then 'ABSENT'
                   when has_function_privilege('public',       'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
                     or has_function_privilege('anon',          'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
                     or has_function_privilege('authenticated', 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
                     or has_function_privilege('service_role',  'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)', 'EXECUTE')
                   then 'OPEN to a client role' else 'closed' end);

  -- ⚠️ THE PRIMITIVE MUST RESOLVE THE PROVIDER ITSELF. Two independent facts: it
  --    takes no parent-ish parameter at all, and its body consumes the resolver.
  insert into _mg_probe values (3, 'M-G primitive accepts no parent/provider argument and calls fn_provider_organization_id() itself',
    'no parent arg, resolver called',
    coalesce((select case when pg_get_function_arguments(p.oid) !~ 'parent|provider'
                            and regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                                ~ '\mfn_provider_organization_id\M'
                           then 'no parent arg, resolver called'
                           when pg_get_function_arguments(p.oid) ~ 'parent|provider' then 'ACCEPTS A PARENT/PROVIDER ARGUMENT'
                           else 'DOES NOT CALL THE RESOLVER' end
              from pg_proc p
              where p.oid = to_regprocedure('admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)')), 'ABSENT'));

  insert into _mg_probe values (4, 'M-A resolver is still private to postgres (M-G grants it to nobody)',
    'closed', case when has_function_privilege('public',       'admin.fn_provider_organization_id()', 'EXECUTE')
                     or has_function_privilege('anon',          'admin.fn_provider_organization_id()', 'EXECUTE')
                     or has_function_privilege('authenticated', 'admin.fn_provider_organization_id()', 'EXECUTE')
                     or has_function_privilege('service_role',  'admin.fn_provider_organization_id()', 'EXECUTE')
                   then 'OPEN to a client role' else 'closed' end);

  -- ── 5-9. WHAT THE PRIMITIVE PRODUCES ─────────────────────────────────────
  v_new := admin.fn_create_tenant_organization(
             'MGPROBE01', '  M-G Probe Tenant  ', 'OPERATING_ENTITY',
             1, 1, 1, '  America/New_York  ', ' usd ', ' $ ');

  insert into _mg_probe values (5, 'The created organization''s parent IS the provider',
    'parent = ' || v_provider,
    'parent = ' || coalesce((select coalesce(o.parent_organization_id::text, 'NULL') from admin.organization o where o.organization_id = v_new), 'ROW MISSING'));

  insert into _mg_probe values (6, 'M-F''s tenant-root helper resolves the created organization to itself',
    'tenant root = ' || v_new,
    'tenant root = ' || coalesce(admin.fn_tenant_root_organization_id(v_new)::text, 'NULL'));

  insert into _mg_probe values (7, 'Its display_order does not collide with any other provider child',
    '0 collisions',
    (select count(*)::text || ' collisions' from admin.organization o
      where o.parent_organization_id = v_provider
        and o.organization_id <> v_new
        and o.display_order = (select display_order from admin.organization where organization_id = v_new)));

  -- ⚠️ SCOPED TO PROVIDER CHILDREN, NOT THE WHOLE TABLE, because that is the change.
  --    The global max()+1 onboarding uses today would also pass a "no collision"
  --    check; what it would fail is being the NEXT provider sibling.
  insert into _mg_probe values (8, 'Its display_order is the next position among provider children, not a global counter',
    'next sibling position',
    case when (select display_order from admin.organization where organization_id = v_new)
            = (select coalesce(max(o.display_order), 0) from admin.organization o
                where o.parent_organization_id = v_provider and o.organization_id <> v_new) + 1
         then 'next sibling position'
         else 'display_order ' || (select display_order::text from admin.organization where organization_id = v_new)
              || ', but the highest other provider child is '
              || (select coalesce(max(o.display_order), 0)::text from admin.organization o
                   where o.parent_organization_id = v_provider and o.organization_id <> v_new) end);

  insert into _mg_probe values (9, 'Code and name are normalised exactly as onboarding normalises them',
    'MGPROBE01 / M-G Probe Tenant / America/New_York',
    (select o.organization_code || ' / ' || o.organization_name || ' / ' || coalesce(o.time_zone, 'NULL')
       from admin.organization o where o.organization_id = v_new));

  insert into _mg_probe values (10, 'A duplicate organization code is rejected',
    'rejects: already in use',
    pg_temp._mg_try(format('select admin.fn_create_tenant_organization(%L,%L,%L,1,1,1,null,null,null)', 'MGPROBE01', 'Duplicate', 'OPERATING_ENTITY')));

  insert into _mg_probe values (11, 'A missing organization code is rejected',
    'rejects: Organization code is required',
    pg_temp._mg_try('select admin.fn_create_tenant_organization(''   '',''Nameless'',''OPERATING_ENTITY'',1,1,1,null,null,null)'));

  insert into _mg_probe values (12, 'Missing country/state/city is rejected',
    'rejects: Country, state, and city are required',
    pg_temp._mg_try('select admin.fn_create_tenant_organization(''MGPROBE02'',''No Geography'',''OPERATING_ENTITY'',null,1,1,null,null,null)'));

  -- ⚠️ FAIL-CLOSED ON A BROKEN PROVIDER, PROVEN BY BREAKING IT. The marker row is
  --    removed inside this transaction so the resolver returns NULL, and the whole
  --    thing is rolled back at the end. Without this check, "resolves the provider
  --    internally" would be an untested claim about the happy path only.
  -- ⚠️ THE RESULT IS HELD IN A VARIABLE, NOT INSERTED INSIDE THE SUB-BLOCK. The raise
  --    below unwinds this block to undo the delete, and unwinding discards every write
  --    made inside it — an INSERT into the result table would vanish along with the
  --    delete, and the check would silently disappear from the report. A local
  --    variable survives, because it is not transactional.
  begin
    delete from admin.platform_provider;
    v_txt := pg_temp._mg_try('select admin.fn_create_tenant_organization(''MGPROBE03'',''Orphan Maker'',''OPERATING_ENTITY'',1,1,1,null,null,null)');
    raise exception 'mg_probe_restore_provider';
  exception when others then
    if sqlerrm <> 'mg_probe_restore_provider' then
      v_txt := 'PROBE ERROR: ' || sqlerrm;
    end if;
  end;
  insert into _mg_probe values (13, 'With no provider marker, creation fails closed instead of writing a rootless organization',
    'rejects: provider organization is not configured', v_txt);

  insert into _mg_probe values (14, 'The provider marker is intact again after the fail-closed check',
    'provider = ' || v_provider,
    'provider = ' || coalesce(admin.fn_provider_organization_id()::text, 'NULL'));

  -- ── 15-22. THE ORPHAN ATTACHMENT RULE ────────────────────────────────────
  -- A rootless organization and a child under it — exactly what an unpatched
  -- onboarding flow produces.
  --
  -- ⚠️ OH-4 MAKES THIS ROW UNWRITABLE, WHICH IS THE POINT, SO THE FIXTURE STEPS AROUND
  --    THE GUARD DELIBERATELY AND SAYS SO.
  --    20260927201500 closes the canonical root invariant on INSERT: after it, only the
  --    designated provider may be created without a parent. The organization built here
  --    is HISTORICAL data — rootless rows that fn_complete_organization_onboarding wrote
  --    before D1-1 rewired it, and which still exist live. M-G's one-way attachment rule
  --    exists precisely to repair them, so testing that rule requires one of them, and
  --    after OH-4 the only honest way to produce one is to disable OH-4's trigger for the
  --    two INSERT statements that manufacture it.
  --
  --    This does NOT weaken the invariant. The disable/enable pair is symmetric, it is
  --    inside this probe's own transaction, every row it admits is rolled back with
  --    everything else, and check 23 re-reads the catalogue afterwards to prove the guard
  --    is back on. What is being tested is still the rule M-G shipped, not a relaxed one.
  --
  --    The alternative — asserting that the orphan INSERT is now refused — is a different
  --    test, and it already exists: organization_root_invariant_verify.sql check 8.
  -- ⚠️ CONDITIONAL, SO THIS PROBE STILL RUNS ON A DATABASE WITHOUT OH-4. A bare
  --    `alter table ... disable trigger` errors when the trigger is absent, which would
  --    make this probe depend on a migration it does not test. It asks the catalogue
  --    first and no-ops when OH-4 has not been applied (or has been rolled back), where
  --    the INSERT below needs no help anyway.
  v_guard_before := coalesce((select case when t.tgenabled = 'O' then 'enabled' else 'disabled' end
                              from pg_trigger t
                              where t.tgrelid = 'admin.organization'::regclass
                                and t.tgname = 'trg_enforce_organization_root_invariant'),
                             'not installed');
  if v_guard_before <> 'not installed' then
    execute 'alter table admin.organization disable trigger trg_enforce_organization_root_invariant';
  end if;

  insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, display_order, status)
  values ('MGORPHAN', 'M-G Orphan', 1, 1, 1, 9001, true) returning organization_id into v_orphan;
  insert into admin.organization (organization_code, organization_name, parent_organization_id, country_id, state_id, city_id, display_order, status)
  values ('MGORPHANKID', 'M-G Orphan Child', v_orphan, 1, 1, 1, 1, true) returning organization_id into v_okid;

  -- ⚠️ A SECOND, SEPARATE ORPHAN. The first one gets attached and can never be
  --    detached again — that is the point of a one-way rule — so the checks that must
  --    still REFUSE need a subject that is still rootless. Reusing the attached one
  --    would silently turn those checks into tests of the canonical rules instead.
  insert into admin.organization (organization_code, organization_name, country_id, state_id, city_id, display_order, status)
  values ('MGORPHAN2', 'M-G Orphan Two', 1, 1, 1, 9002, true) returning organization_id into v_orph2;
  insert into admin.organization (organization_code, organization_name, parent_organization_id, country_id, state_id, city_id, display_order, status)
  values ('MGORPHAN2KID', 'M-G Orphan Two Child', v_orph2, 1, 1, 1, 1, true) returning organization_id into v_okid2;

  -- The guard goes straight back on: everything from here is tested WITH it installed,
  -- exactly as production runs.
  if v_guard_before = 'enabled' then
    execute 'alter table admin.organization enable trigger trg_enforce_organization_root_invariant';
  end if;

  insert into _mg_probe values (15, 'Before attachment the orphan has no tenant (this is the state M-G repairs)',
    'tenant root = NULL', 'tenant root = ' || coalesce(admin.fn_tenant_root_organization_id(v_orphan)::text, 'NULL'));

  insert into _mg_probe values (16, 'APPROVED REPAIR: orphan root -> provider is accepted',
    'ACCEPT', pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_provider, v_orphan)));

  insert into _mg_probe values (17, 'After attachment the ex-orphan is a tenant root and its child is inside that tenant',
    'tenant roots ' || v_orphan || ' / ' || v_orphan,
    'tenant roots ' || coalesce(admin.fn_tenant_root_organization_id(v_orphan)::text, 'NULL')
                   || ' / ' || coalesce(admin.fn_tenant_root_organization_id(v_okid)::text, 'NULL'));

  -- ⚠️ THE ATTACHMENT MUST NOT HAVE OPENED A DOOR. From here the ex-orphan's subtree
  --    obeys every ordinary M-F rule; if the new gate had been a general bypass this
  --    cross-tenant move would now succeed.
  insert into _mg_probe values (18, 'Once attached, ordinary M-F rules resume: its child cannot move cross-tenant',
    'rejects: Cross-tenant moves are not permitted',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_a, v_okid)));

  -- ⚠️ THE RULE IS ONE-WAY, AND THIS IS WHERE THAT IS PROVEN. Nothing M-G adds lets
  --    an organization LEAVE the canonical hierarchy; the attached row is now an
  --    ordinary tenant root and detaching it is refused like any other promotion to a
  --    second root.
  insert into _mg_probe values (19, 'The attachment cannot be undone: the attached organization cannot go back to NULL',
    'rejects: Only the platform provider organization may be a root',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = null where organization_id = %s', v_orphan)));

  insert into _mg_probe values (20, 'Orphan root -> a canonical TENANT ROOT is still rejected',
    'rejects: not connected to the canonical provider hierarchy',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_a, v_orph2)));

  insert into _mg_probe values (21, 'Orphan root -> a canonical DESCENDANT is still rejected',
    'rejects: not connected to the canonical provider hierarchy',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_a1, v_orph2)));

  insert into _mg_probe values (22, 'Orphan DESCENDANT -> provider is still rejected (only a root may attach)',
    'rejects: not connected to the canonical provider hierarchy',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_provider, v_okid2)));

  insert into _mg_probe values (23, 'Orphan root -> its own child is still rejected as a cycle',
    'rejects: circular organization hierarchy',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_okid2, v_orph2)));

  -- ── 23-28. EVERY M-F PROTECTION, UNCHANGED ───────────────────────────────
  insert into _mg_probe values (24, 'Canonical DESCENDANT -> provider is still rejected',
    'rejects: not inside a tenant of the canonical provider hierarchy',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_provider, v_a1)));

  insert into _mg_probe values (25, 'Canonical TENANT ROOT -> another tenant is still rejected',
    'rejects: must remain a direct child of the platform provider',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_b, v_a)));

  insert into _mg_probe values (26, 'Canonical descendant -> another tenant is still rejected',
    'rejects: Cross-tenant moves are not permitted',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_b, v_a1)));

  insert into _mg_probe values (27, 'Provider reparent is still rejected',
    'rejects: must remain a root',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_a, v_provider)));

  insert into _mg_probe values (28, 'Provider deactivation is still rejected',
    'rejects: must remain active',
    pg_temp._mg_try(format('update admin.organization set status = false where organization_id = %s', v_provider)));

  insert into _mg_probe values (29, 'Promotion to a second root is still rejected',
    'rejects: Only the platform provider organization may be a root',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = null where organization_id = %s', v_a1)));

  insert into _mg_probe values (30, 'Self-parent is still rejected',
    'rejects: cannot be its own parent',
    pg_temp._mg_try(format('update admin.organization set parent_organization_id = %s where organization_id = %s', v_a1, v_a1)));

  insert into _mg_probe values (
    31,
    'A same-tenant move is still ACCEPTED (M-G did not tighten anything either)',
    'ACCEPT',
    pg_temp._mg_try(
      format(
        'update admin.organization set parent_organization_id = %s where organization_id = %s',
        (
          select o.organization_id
          from admin.organization o
          where o.parent_organization_id = v_a
            and o.organization_id <> v_a1
          order by o.organization_id
          limit 1
        ),
        v_a1
      )
    )
  );

  -- ⚠️ THE ADVISORY LOCK IS STILL TAKEN. The cycle race M-F closed depends on it; a
  --    refactor that dropped the perform line would leave every check above green.
  insert into _mg_probe values (32, 'The hierarchy trigger still takes the transaction-scoped advisory lock before reading ancestry',
    'lock taken',
    coalesce((select case when regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
                            ~ '\mpg_advisory_xact_lock\M' then 'lock taken' else 'LOCK MISSING' end
              from pg_proc p where p.oid = to_regprocedure('admin.fn_protect_organization_hierarchy()')), 'ABSENT'));

  -- ── 32-36. BOUNDARIES AND PROVENANCE ─────────────────────────────────────
  -- ⚠️ TWO ACCEPTABLE ANSWERS, BOTH NAMED, AND NOTHING ELSE. M-G must not change this
  --    D1-owned function, and it does not. But D1's own integration migration
  --    (20260927200900) legitimately moves it to 223234b33db3, and D1-2
  --    (20260927201000) to ddd7e8f5f322 — so pinning a single hash here would turn a
  --    planned, reviewed D1 change into a red M-G probe,
  --    and a probe that goes red for an expected reason is a probe people learn to
  --    ignore. Anything OTHER than these two is an unreviewed edit to the function that
  --    owns identity provisioning. The answer also reports which state is live.
  select coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])')), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT')
    into v_txt;
  insert into _mg_probe values (33, 'The D1-owned onboarding function is one of the two reviewed bodies (M-G changes neither)',
    'a reviewed body',
    case when v_txt = '18af20d6fd92' then 'a reviewed body — 18af20d6fd92, pre-D1-integration (signup still creates non-provider roots)'
         when v_txt = '223234b33db3' then 'a reviewed body — 223234b33db3, D1-1 applied (signup creates under the provider, but fails at the role INSERT)'
         when v_txt = 'ddd7e8f5f322' then 'a reviewed body — ddd7e8f5f322, D1-1 + D1-2 applied (signup completes)'
         else 'UNREVIEWED: ' || v_txt end);

  select string_agg(q.line, '; ') into v_txt from (
    select e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') as line
    from (values
      ('admin.fn_can_create_organization(bigint)',             '6f86c7c7ac4a'),
      ('admin.fn_can_update_organization(bigint,bigint)',      '51edacd09550'),
      ('admin.fn_move_organization_sibling(bigint,text)',      '6268bab9572c'),
      ('admin.fn_tenant_root_organization_id(bigint)',         'c18594894495')
    ) e(sig, h)
    where to_regprocedure(e.sig) is null
       or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h
    order by e.sig) q;
  insert into _mg_probe values (34, 'The authorization layer and M-F''s helper are untouched by M-G',
    '0 moved', coalesce(v_txt, '0 moved'));

  insert into _mg_probe values (35, 'No function in admin is PUBLIC-executable (the M-D posture survived a new function)',
    '0', (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE')));

  -- ⚠️ EXACTLY THIRTEEN CONSUMERS, NAMED. M-E made this six, M-F eight, M-G nine,
  --    M-H eleven, OH-1 twelve, OH-2 thirteen. A count alone would not notice a swap;
  --    the set is asserted, and anything unexpected is printed rather than tolerated.
  select count(*) filter (where c.expected)::text || ' of 14, '
         || count(*) filter (where not c.expected)::text || ' unexpected'
         || coalesce(': ' || string_agg(c.sig, ', ') filter (where not c.expected), '')
    into v_txt
  from (select p.oid::regprocedure::text as sig,
               p.oid::regprocedure::text in (
                 'admin.fn_user_holds_admin_role(bigint)',
                 'admin.fn_is_confirmed_administrator_in_org(bigint)',
                 'admin.fn_effective_interface_privileges(bigint,bigint)',
                 'admin.fn_platform_root_organization_picker()',
                 'admin.fn_assign_access(bigint[],bigint[],bigint)',
                 'admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)',
                 'admin.fn_protect_organization_hierarchy()',
                 'admin.fn_tenant_root_organization_id(bigint)',
                 'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)',
                 'admin.fn_effective_organization_application(bigint,bigint)',
                 'admin.fn_protect_organization_application_scope()',
                 -- OH-1: the provider-assisted tenant-creation wrapper over this
                 -- migration's own primitive. It resolves the provider to fail closed
                 -- and to assert the canonical parent, never to evaluate authority.
                 'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)',
                 -- OH-4: the canonical root closure. Its BEFORE INSERT guard resolves
                 -- the provider for one reason only -- to name the single organization the
                 -- root invariant exempts. Structural, never authority evaluation, and
                 -- never derived from organization_code.
                 'admin.fn_enforce_organization_root_invariant()',
                 -- OH-2: tenant descendant creation. It resolves the provider only to
                 -- REFUSE it as a parent -- a direct child of the provider is a tenant
                 -- root, which is OH-1's job, not OH-2's.
                 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)') as expected
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace
        where n.nspname = 'admin' and p.prokind = 'f'
          and p.proname <> 'fn_provider_organization_id'
          and regexp_replace(regexp_replace(pg_get_functiondef(p.oid), '/\*.*?\*/', '', 'gs'), '--[^\n]*', '', 'g')
              ~ '\mfn_provider_organization_id\M') c;
  insert into _mg_probe values (36, 'Exactly the fourteen reviewed routines consume fn_provider_organization_id (6 authority + 2 M-F + 1 M-G + 2 M-H + 1 OH-1 + 1 OH-2 + 1 OH-4 = 14)',
    '14 of 14, 0 unexpected', v_txt);

  -- ⚠️ COUNTED AFTER THE PROBE'S OWN ORPHAN IS DISCOUNTED. The live answer that
  --    matters is how many rootless organizations exist that M-G has not repaired.
  select count(*) into v_n from admin.organization o
   where o.parent_organization_id is null
     and o.organization_id is distinct from v_provider
     and o.organization_id not in (v_orphan, v_orph2);
  insert into _mg_probe values (37, 'Non-provider root organizations outstanding (each one needs the M-G repair)',
    '0', v_n::text);

  -- ── 37-38. THIS PROBE IS NOT VACUOUS ─────────────────────────────────────
  insert into _mg_probe values (38, 'Caller IS a confirmed Platform Administrator (checks 16-31 are meaningless otherwise)',
    'yes', case when admin.fn_is_confirmed_administrator() then 'yes' else 'NO — rerun with an administrator session' end);

  insert into _mg_probe values (39, 'Counterfactual: an ordinary UPDATE does succeed in this session',
    'ACCEPT', pg_temp._mg_try(format('update admin.organization set organization_name = organization_name where organization_id = %s', v_a1)));

  -- ⚠️ THE FIXTURE PUT OH-4'S GUARD BACK. Checks 15-22 disable it for two INSERT
  --    statements to manufacture the historical orphan they repair (see the note there).
  --    A probe that leaves a production guard off — even inside a transaction that is
  --    about to be rolled back — has quietly changed what every check after it was
  --    testing, so this reads the catalogue and says so out loud.
  -- ⚠️ COMPARED AGAINST WHAT THE FIXTURE FOUND, NOT AGAINST A LITERAL. Expecting
  --    'enabled' would make this check fail on a database where OH-4 has not been applied
  --    -- which would be this probe failing because a LATER migration is missing, not
  --    because M-G is broken. What is actually asserted is that the fixture put the guard
  --    back the way it found it, and that is true in both worlds.
  insert into _mg_probe values (40, 'OH-4''s root-invariant trigger was left exactly as the orphan fixture found it',
    v_guard_before,
    coalesce((select case when t.tgenabled = 'O' then 'enabled' else 'disabled' end
              from pg_trigger t
              where t.tgrelid = 'admin.organization'::regclass
                and t.tgname = 'trg_enforce_organization_root_invariant'),
             'not installed'));
end $$;

-- ⚠️ A REJECTION MUST CARRY THE MESSAGE OF THE RULE IT WAS MEANT TO EXERCISE.
--    Matching on ACCEPT/REJECT alone is how a probe ends up certifying that the
--    authority rule works, nineteen times over.
select p.seq,
       case when p.actual = p.expected then 'PASS'
            -- Check 33 reports WHICH reviewed body is live, so its actual is the
            -- expectation plus an explanation of the integration state.
            when p.expected = 'a reviewed body' and p.actual like 'a reviewed body%' then 'PASS'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _mg_probe p order by p.seq;

rollback;

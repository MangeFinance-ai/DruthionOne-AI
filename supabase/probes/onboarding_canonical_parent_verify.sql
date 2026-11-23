-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — D1 integration  onboarding canonical parent (20260927200900)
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
-- auth.uid() resolves to such a user.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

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
  -- ── check 29 (atomicity) fixture. See the block for what each one is for. ──
  v_atom_user   bigint;   v_atom_auth   uuid;    v_atom_seen  bigint;
  v_caller_auth uuid;     v_atom_path   text;
  v_atom_state  text;     v_atom_msg    text;   v_atom_seed  text;
  v_decoy_app   bigint;   -- application_id for the decoy role; v_apps[1], never hard-coded
  v_seq         text;     v_seq_before  bigint;  v_seq_after  bigint;
  v_uo_before   bigint;   v_role_before bigint;  v_oa_before  bigint;
  v_org_delta   bigint;   v_uo_delta    bigint;
  v_role_delta  bigint;   v_oa_delta    bigint;
  -- ⚠️ The fallback membership is identified by its BUSINESS KEY (user_id,
  --    organization_id), never by user_organization_id. That surrogate is uuid on the
  --    live database and bigint nowhere; holding it in a variable is how an earlier
  --    probe earned "invalid input syntax for type bigint". There is no surrogate here.
  v_restore_uo_user bigint;   v_restore_uo_org bigint;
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
  -- ⚠️ A REVIEWED SET, NOT ONE HASH, AND THE REASON IS DURABILITY. This probe proves the
  --    canonical-parent change; that change survives every later reviewed edit to the
  --    same function, so pinning one hash would turn D1-2 (20260927201000) — a planned
  --    fix — into a red D1-1 probe. A probe that goes red for an expected reason is one
  --    people learn to ignore. 18af20d6fd92 is excluded on purpose: that is the
  --    pre-D1-1 body, and this probe must fail on it. Anything outside the set is an
  --    unreviewed edit to the function that owns identity provisioning.
  select coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(v_sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT') into v_hash;
  insert into _d1_probe values (2, 'Onboarding function is a reviewed body at or after the D1-1 canonical-parent change',
    'a reviewed body',
    case when v_hash = '223234b33db3' then 'a reviewed body — 223234b33db3, D1-1 applied'
         when v_hash = 'ddd7e8f5f322' then 'a reviewed body — ddd7e8f5f322, D1-1 + D1-2 applied'
         when v_hash = '18af20d6fd92' then 'PRE-D1-1: 18af20d6fd92 — the canonical-parent change is NOT applied'
         else 'UNREVIEWED: ' || v_hash end);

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

  insert into _d1_probe values (7, 'THE FIX: the organization signup creates is a direct child of the provider',
    'parent = ' || v_provider,
    'parent = ' || coalesce((select coalesce(o.parent_organization_id::text, 'NULL') from admin.organization o where o.organization_id = v_org), 'ROW MISSING'));

  insert into _d1_probe values (8, 'It resolves as its own tenant root (it is inside the canonical hierarchy)',
    'tenant root = ' || v_org, 'tenant root = ' || coalesce(admin.fn_tenant_root_organization_id(v_org)::text, 'NULL'));

  insert into _d1_probe values (9, 'It is NOT a non-provider root (the defect this migration removes)',
    'not a root', case when (select parent_organization_id from admin.organization where organization_id = v_org) is null
                       then 'STILL A NON-PROVIDER ROOT' else 'not a root' end);

  insert into _d1_probe values (10, 'display_order is the next position among provider children, not a global counter',
    'next sibling position',
    case when (select display_order from admin.organization where organization_id = v_org)
            = (select coalesce(max(o.display_order), 0) from admin.organization o
                where o.parent_organization_id = v_provider and o.organization_id <> v_org) + 1
         then 'next sibling position'
         else 'display_order ' || (select display_order::text from admin.organization where organization_id = v_org) end);

  insert into _d1_probe values (11, 'Code, name, time zone and currency are normalised exactly as before',
    'D1PROBE01 / D1 Probe Company / America/New_York / usd / $',
    (select o.organization_code || ' / ' || o.organization_name || ' / ' || coalesce(o.time_zone, 'NULL')
              || ' / ' || coalesce(o.currency_code, 'NULL') || ' / ' || coalesce(o.currency_symbol, 'NULL')
       from admin.organization o where o.organization_id = v_org));

  insert into _d1_probe values (12, 'The organization is active',
    'true', (select o.status::text from admin.organization o where o.organization_id = v_org));

  insert into _d1_probe values (13, 'Exactly ONE organization row was created',
    '1 new', ((select count(*) from admin.organization) - v_before)::text || ' new');

  -- ── D1-owned provisioning: every one of these must be untouched ──────────
  insert into _d1_probe values (14, 'app_user.organization_id now points at the new organization',
    v_org::text, coalesce((select a.organization_id::text from admin.app_user a where a.user_id = v_user), 'NULL'));

  insert into _d1_probe values (15, 'user_organization membership created, is_primary and active',
    '1 row, primary, active',
    coalesce((select count(*)::text || ' row, ' || case when bool_and(uo.is_primary) then 'primary' else 'NOT PRIMARY' end
                     || ', ' || case when bool_and(uo.status) then 'active' else 'INACTIVE' end
              from admin.user_organization uo where uo.user_id = v_user and uo.organization_id = v_org), '0 rows'));

  insert into _d1_probe values (16, 'An organization-scoped role was created, never the global ADMIN role_code',
    'D1PROBE01_ADMIN scoped to ' || v_org,
    coalesce((select r.role_code || ' scoped to ' || coalesce(r.organization_id::text, 'GLOBAL (organization_id NULL)')
              from admin.role r where r.role_id = v_role), 'ROLE MISSING'));

  insert into _d1_probe values (17, 'organization_role links the role to the organization',
    '1 row', (select count(*)::text || ' row' from admin.organization_role orl where orl.organization_id = v_org and orl.role_id = v_role));

  insert into _d1_probe values (18, 'Every selected application is provisioned to the organization',
    array_length(v_apps, 1)::text || ' row(s)',
    (select count(*)::text || ' row(s)' from admin.organization_application oa where oa.organization_id = v_org));

  insert into _d1_probe values (19, 'The FIRST selected application is the default (array order is the only signal)',
    'default = ' || v_apps[1]::text,
    'default = ' || coalesce((select string_agg(oa.application_id::text, ',' order by oa.application_id)
                              from admin.organization_application oa where oa.organization_id = v_org and oa.is_default), 'NONE'));

  insert into _d1_probe values (20, 'role_application associates the role with every selected application',
    array_length(v_apps, 1)::text || ' row(s)',
    (select count(*)::text || ' row(s)' from admin.role_application ra where ra.role_id = v_role));

  insert into _d1_probe values (21, 'role_interface_privilege grants FULL_ACCESS/ALLOW on every active interface of those applications',
    (select count(*)::text || ' row(s)' from admin.application_interface ai where ai.application_id = any(v_apps) and ai.status = true),
    (select count(*)::text || ' row(s)' from admin.role_interface_privilege rip
      join admin.privilege pv on pv.privilege_id = rip.privilege_id
     where rip.role_id = v_role and rip.effect = 'ALLOW' and rip.status = true and pv.privilege_code = 'FULL_ACCESS'));

  insert into _d1_probe values (22, 'user_role holder-cache rows written for the same interfaces',
    (select count(*)::text || ' row(s)' from admin.application_interface ai where ai.application_id = any(v_apps) and ai.status = true),
    (select count(*)::text || ' row(s)' from admin.user_role ur where ur.user_id = v_user and ur.organization_id = v_org));

  insert into _d1_probe values (23, 'The returned payload still carries all four keys',
    'default_application_id, default_application_route, organization_id, role_id',
    (select string_agg(k, ', ' order by k) from jsonb_object_keys(v_r) k));

  -- ── 24-27. THE GUARDS THAT MUST STILL REFUSE ─────────────────────────────
  insert into _d1_probe values (24, 'A second signup by the same account is refused (it now belongs to an organization)',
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

  insert into _d1_probe values (25, 'A duplicate organization code is refused',
    'rejects: already in use',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE01'',''Duplicate'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[1]::bigint[])'));

  insert into _d1_probe values (26, 'A missing organization code is refused',
    'rejects: Organization code is required',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''  '',''Nameless'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[1]::bigint[])'));

  insert into _d1_probe values (27, 'Selecting no application is refused',
    'rejects: Select at least one application',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE03'',''No Apps'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[]::bigint[])'));

  insert into _d1_probe values (28, 'An invalid application id is refused',
    'rejects: One or more selected applications are invalid',
    pg_temp._d1_try('select admin.fn_complete_organization_onboarding(''D1PROBE04'',''Bad Apps'',''OPERATING_ENTITY'',1,1,1,null,null,null,array[987654321]::bigint[])'));

  -- ── 29. ATOMICITY, PROVEN BY PROVOKING A REAL FAILURE AFTER CREATION ─────
  -- ⚠️ THIS IS THE CHECK THAT MATTERS MOST FOR A NESTED SECURITY DEFINER CALL. The
  --    organization is created by a DIFFERENT function; if that ran in its own
  --    transaction, a later failure inside onboarding would leave the organization
  --    behind as an orphaned shell with no owner, no role and no membership.
  --
  -- ⚠️ WHAT THIS CHECK USED TO DO, AND WHY IT WAS NOT TESTING THAT.
  --    It re-ran onboarding as THE SAME CALLER that had already completed the D1PROBE01
  --    signup at checks 7-23, relying on `raise exception` AFTER the call to force the
  --    unwind. The release between checks 24 and 25 clears app_user.organization_id — so
  --    the door guard lets the caller back in — but it does NOT clear the
  --    user_organization row that signup created, and that row is an ACTIVE PRIMARY
  --    membership. Live carries uq_user_organization_active_primary (one active primary
  --    per user), so the second call died inside onboarding on a uniqueness collision
  --    with the probe's OWN earlier scenario, the sub-block reported
  --    'PROBE ERROR: duplicate key value violates unique constraint
  --    "uq_user_organization_active_primary"', and the row count that was supposed to be
  --    the evidence was never reached. The check failed for a reason that had nothing to
  --    do with atomicity.
  --
  --    The collision happened to occur after the organization was created, so the old
  --    check was accidentally near the right stage — but "accidentally" is the problem.
  --    A test whose failure mode is fixture contamination proves nothing about the
  --    system, and it would keep passing or failing for reasons nobody chose.
  --
  -- ⚠️ THE CONSTRAINT IS NOT WEAKENED, DISABLED OR SUPPRESSED. It is left exactly as it
  --    is and simply not collided with: the scenario runs as a DIFFERENT caller that
  --    holds no active primary membership, and the failure is provoked deliberately,
  --    lower down, by something this probe put there on purpose.
  --
  -- ⚠️ THE PROVOCATION IS A role_code COLLISION, AND THE STAGE IS THE POINT.
  --    admin.role.role_code is globally unique, and onboarding computes
  --    upper(btrim(code)) || '_ADMIN' and inserts that role at write 5 of its body, in
  --    the post-D1-2 order recorded in the 20260927201000 header:
  --      1 fn_create_tenant_organization  ← THE ORGANIZATION IS WRITTEN HERE
  --      2 app_user.organization_id       3 user_organization
  --      4 organization_application       5 role   ← THE COLLISION LANDS HERE
  --      6 organization_role   7 role_application   8 role_interface_privilege
  --      9 user_role          10 return payload
  --    Pre-creating a role named D1PROBE05_ADMIN therefore guarantees a failure that can
  --    only be reached with the organization already written, and with four more writes
  --    behind it to roll back. Nothing about user_organization is touched to achieve it.
  v_txt := null;
  v_atom_path := null;
  v_caller_auth := auth.uid();
  v_seq := pg_get_serial_sequence('admin.organization', 'organization_id');

  -- (a) A SEPARATE, CLEAN IDENTITY — never the caller that completed D1PROBE01.
  --     Active, has an auth_user_id, belongs to no organization, and holds no active
  --     primary membership: precisely what onboarding accepts and what the constraint
  --     above is indifferent to.
  select a.user_id, a.auth_user_id into v_atom_user, v_atom_auth
  from admin.app_user a
  where a.status = true
    and a.auth_user_id is not null
    and a.organization_id is null
    and a.user_id is distinct from v_user
    and not exists (select 1 from admin.user_organization uo
                     where uo.user_id = a.user_id and uo.is_primary and uo.status)
  order by a.user_id
  limit 1;

  -- (b) BECOME IT, AND PROVE THE SWITCH TOOK EFFECT. Onboarding derives its caller from
  --     auth.uid(); if the claim GUC this sets is not the one auth.uid() reads, the call
  --     would silently run as the ORIGINAL caller and this check would be measuring the
  --     old collision again under a new name. So the switch is verified, not assumed.
  if v_atom_user is not null then
    perform set_config('request.jwt.claim.sub', v_atom_auth::text, true);
    perform set_config('request.jwt.claim.role', 'authenticated', true);
    perform set_config('test.uid', v_atom_auth::text, true);
    select a.user_id into v_atom_seen from admin.app_user a
     where a.auth_user_id = auth.uid() and a.status = true;
    if v_atom_seen is not distinct from v_atom_user then
      v_atom_path := 'separate identity';
    end if;
  end if;

  -- (c) FALLBACK, ONLY IF (a) OR (b) IS IMPOSSIBLE ON THIS DATABASE. Reuse the original
  --     caller, but first take its existing active primary membership OUT OF THE WAY by
  --     deactivating that one row — the collision is removed rather than the constraint —
  --     and put it back immediately afterwards. Less preferable than a separate identity
  --     because it touches a row an earlier scenario created, which is why it is second.
  if v_atom_path is null then
    perform set_config('request.jwt.claim.sub', v_caller_auth::text, true);
    perform set_config('test.uid', v_caller_auth::text, true);
    select uo.user_id, uo.organization_id into v_restore_uo_user, v_restore_uo_org
    from admin.user_organization uo
    where uo.user_id = v_user and uo.is_primary and uo.status
    order by uo.organization_id limit 1;
    if v_restore_uo_user is not null then
      update admin.user_organization set is_primary = false
       where user_id = v_restore_uo_user and organization_id = v_restore_uo_org
         and is_primary and status;
      v_atom_path := 'original caller, its active primary membership temporarily set non-primary';
      v_atom_user := v_user;
    end if;
  end if;

  if v_atom_path is null then
    v_txt := 'PROBE FIXTURE GAP: no caller could be prepared for the atomicity scenario — no second active app_user with an auth_user_id, no organization and no active primary membership exists, the session identity could not be switched, and the original caller holds no active primary membership to stand down.';
  else
    -- (d) THE DELIBERATE DOWNSTREAM FAILURE.
    --
    --     organization_id STAYS NULL. fn_protect_role_scope opens with
    --         if new.organization_id is not null then ... organization_application ...
    --     (live semantics, recorded verbatim in the 20260927201000 migration header:
    --     it refuses any ORGANIZATION-OWNED role whose (organization_id, application_id)
    --     pair is not provisioned). A role that owns no organization never enters that
    --     branch, so the decoy needs no organization_application row and no artificial
    --     authorization graph is built for it. The trigger is not weakened or bypassed —
    --     it is simply not applicable to a non-organization row.
    --
    --     application_id IS NOT NULL, because admin.role.application_id is NOT NULL live.
    --     It is taken from v_apps[1] — the FIRST id of the very same validated, active
    --     application array this block passes to fn_complete_organization_onboarding
    --     below, which is also the array checks 18-20 already proved onboarding accepts.
    --     Nothing is invented for the decoy and nothing is hard-coded.
    --
    --     status false so it grants nobody anything. It exists for a few statements and
    --     only to occupy the globally UNIQUE role_code the call will try to claim.
    v_decoy_app := v_apps[1];

    -- ⚠️ Seeded inside its own sub-block. If a constraint or trigger on this database
    --    refuses the decoy, that must surface as a NAMED fixture gap in check 29 — not as
    --    an unhandled exception that aborts the DO block and silently loses checks 30-33.
    --    This is exactly how live reported application_id's NOT NULL constraint (23502).
    begin
      if v_decoy_app is null
         or not exists (select 1 from admin.application a
                         where a.application_id = v_decoy_app and a.status = true) then
        raise exception 'the first selected application (%) is not a valid active application', coalesce(v_decoy_app::text, 'NULL')
          using errcode = 'check_violation';
      end if;
      insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
      values ('D1PROBE05_ADMIN', 'D1 probe atomicity decoy',
              'Probe-only row occupying a role_code; deleted before this block ends.',
              null, v_decoy_app, false);
      v_atom_seed := 'seeded';
    exception when others then
      get stacked diagnostics v_atom_state = returned_sqlstate;
      v_atom_msg  := sqlerrm;
      v_atom_seed := null;
    end;

    if v_atom_seed is null then
      v_txt := 'PROBE FIXTURE GAP: the decoy role_code D1PROBE05_ADMIN could not be seeded ['
               || coalesce(v_atom_state, 'none') || ']: ' || coalesce(v_atom_msg, 'n/a')
               || ' — without it there is no provocation strictly after the organization INSERT.';
    else
    -- the seed sub-block borrowed these two; clear them so what they hold below is the
    -- outcome of the onboarding call and nothing else.
    v_atom_state := null;  v_atom_msg := null;

    select count(*) into v_n          from admin.organization;
    select count(*) into v_uo_before  from admin.user_organization;
    select count(*) into v_role_before from admin.role;
    select count(*) into v_oa_before  from admin.organization_application;
    -- ⚠️ THE SEQUENCE IS THE PROOF THE ROW WAS EVER WRITTEN. A rolled-back INSERT leaves
    --    no row to count, so "0 organizations survived" alone is also what a call that
    --    failed BEFORE creating anything would produce. Sequence consumption is not
    --    transactional: if organization_id advanced, the INSERT happened and was undone.
    v_seq_before := (select coalesce(pg_sequence_last_value(v_seq::regclass), 0));

    begin
      perform admin.fn_complete_organization_onboarding(
                'D1PROBE05', 'Atomicity Check', 'OPERATING_ENTITY',
                1, 1, 1, null, null, null, v_apps);
      v_atom_state := 'NO FAILURE';
      v_atom_msg   := 'onboarding succeeded — the provocation did not fire';
    exception when others then
      get stacked diagnostics v_atom_state = returned_sqlstate;
      v_atom_msg := sqlerrm;
    end;

    v_seq_after := (select coalesce(pg_sequence_last_value(v_seq::regclass), 0));

    -- ⚠️ MEASURE BEFORE UNDOING. The four survivor deltas are taken here, while the
    --    fixture is still in place, because every "before" count was taken with the
    --    decoy row present. Measuring after the decoy is deleted would report -1 role
    --    — an artefact of the cleanup, not a survivor of the failed call.
    v_org_delta  := (select count(*) from admin.organization)             - v_n;
    v_uo_delta   := (select count(*) from admin.user_organization)        - v_uo_before;
    v_role_delta := (select count(*) from admin.role)                     - v_role_before;
    v_oa_delta   := (select count(*) from admin.organization_application) - v_oa_before;

    raise notice 'check 29 fixture: % | caller app_user % | decoy application_id % (v_apps[1] of %) | sqlstate % | organization_id sequence % -> % | survivors %/%/%/%',
      v_atom_path, v_atom_user, v_decoy_app, v_apps, coalesce(v_atom_state, 'none'),
      v_seq_before, v_seq_after, v_org_delta, v_uo_delta, v_role_delta, v_oa_delta;
    end if;

    -- (e) UNDO THE FIXTURE, only now that the measurement is taken. This runs on BOTH
    --     paths — including the seeding gap — so the borrowed identity and the borrowed
    --     membership are always handed back exactly as they were found.
    delete from admin.role where role_code = 'D1PROBE05_ADMIN';
    if v_restore_uo_user is not null then
      update admin.user_organization set is_primary = true
       where user_id = v_restore_uo_user and organization_id = v_restore_uo_org
         and status;
    end if;
    perform set_config('request.jwt.claim.sub', v_caller_auth::text, true);
    perform set_config('test.uid', v_caller_auth::text, true);
  end if;

  insert into _d1_probe values (29, 'Atomicity: onboarding fails at its role INSERT — after the nested call created the organization — and the organization, membership, role and application rows all roll back with it',
    'failed 23505 after the organization was written; 0 organization / 0 membership / 0 role / 0 application rows survived',
    coalesce(v_txt,
      case when v_atom_state is distinct from '23505'
             then 'FAILED FOR THE WRONG REASON [' || coalesce(v_atom_state, 'none') || ']: ' || coalesce(v_atom_msg, 'n/a')
           when v_seq_after <= v_seq_before
             then 'the call never reached the organization INSERT (organization_id sequence did not advance), so this proves nothing about atomicity'
           else 'failed 23505 after the organization was written; '
                || v_org_delta::text  || ' organization / '
                || v_uo_delta::text   || ' membership / '
                || v_role_delta::text || ' role / '
                || v_oa_delta::text   || ' application rows survived'
      end));

  -- ── 30-33. BOUNDARIES AND PROVENANCE ─────────────────────────────────────
  insert into _d1_probe values (30, 'The D2 objects this depends on are untouched',
    '0 moved',
    coalesce((select string_agg(e.sig || ' is ' || coalesce(left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12), 'ABSENT'), '; ' order by e.sig)
              from (values (v_prim, '8f7848141f6e'),
                           ('admin.fn_protect_organization_hierarchy()', '7bf95f66229e'),
                           ('admin.fn_tenant_root_organization_id(bigint)', 'c18594894495')) e(sig, h)
              where to_regprocedure(e.sig) is null
                 or left(md5(replace(replace(pg_get_functiondef(to_regprocedure(e.sig)), E'\r\n', E'\n'), E'\r', E'\n')), 12) is distinct from e.h), '0 moved'));

  insert into _d1_probe values (31, 'No function in admin is PUBLIC-executable (the M-D posture is intact)',
    '0', (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'admin' and p.prokind = 'f' and has_function_privilege('public', p.oid, 'EXECUTE')));

  insert into _d1_probe values (32, 'Non-provider root organizations outstanding',
    '0', (select count(*)::text from admin.organization o
           where o.parent_organization_id is null and o.organization_id is distinct from v_provider));

  insert into _d1_probe values (33, 'Counterfactual: this session CAN read admin.organization (checks 7-13 are not silently empty)',
    'true', (select (count(*) > 0)::text from admin.organization));
end $$;

select p.seq,
       case when p.actual = p.expected then 'PASS'
            -- Check 2 reports WHICH reviewed body is live, so its actual is the
            -- expectation plus the integration state.
            when p.expected = 'a reviewed body' and p.actual like 'a reviewed body%' then 'PASS'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _d1_probe p order by p.seq;

-- ⚠️ EVERY ROW THIS PROBE WROTE — organizations, memberships, roles, grants — is
--    discarded here. It is a read-only probe that happens to exercise write paths.
rollback;

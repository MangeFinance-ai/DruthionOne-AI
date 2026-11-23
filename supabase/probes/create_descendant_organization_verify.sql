-- ═══════════════════════════════════════════════════════════════════════════════
-- PROBE — OH-2  tenant descendant organization creation  (20260927201400)
--
-- Run in the Supabase SQL editor. Opens a transaction, BUILDS ITS OWN AUTHORIZATION
-- FIXTURE, exercises the real function as real callers, and ends in ROLLBACK.
-- Nothing it writes survives.
--
-- ⚠️ NO psql META-COMMANDS. No \i, \echo, \pset. Pure SQL.
--
-- ⚠️ IT NO LONGER DEPENDS ON A LIVE USER HAPPENING TO HOLD THE RIGHT PRIVILEGES.
--    The previous version discovered its callers and reported a fixture gap when no
--    real employee happened to be a tenant administrator with ORGANIZATIONS/CREATE —
--    which is the normal state of a live database, so the behavioural half of the
--    probe never ran. This version CONSTRUCTS the authorization graph it needs inside
--    a subtransaction and then destroys it. The behavioural checks therefore execute
--    against the real function, every time, on any database.
--
-- ⚠️ THE FIXTURE WRITES D1-OWNED TABLES — app_user, user_role, user_organization,
--    role, role_interface_privilege — AND THAT IS DELIBERATE AND BOUNDED. Every write
--    happens inside a PL/pgSQL exception block that is forced to unwind, inside an
--    outer transaction that ends in ROLLBACK. No production function, policy, grant or
--    schema object is touched. Checks 34-36 then MEASURE that nothing survived: the
--    fixture rows are gone, and every one of those tables has the same row count and
--    the same content checksum it had before the probe started. That is the proof, not
--    the assumption that "ROLLBACK should handle it".
--
-- ⚠️ THE DB ROLE STAYS postgres; ONLY THE JWT CLAIMS ARE SIMULATED. No SET ROLE
--    anywhere — the editor's session must stay able to read the catalog, build the
--    fixture and roll back. auth.uid() reads the request GUCs, not the session role,
--    so every function still resolves the simulated caller. Checks 8-11 therefore test
--    the ACL with has_function_privilege rather than by calling as each role.
--
-- THE AUTHORIZATION GRAPH THE FIXTURE BUILDS, AND WHY EACH ROW IS NEEDED
--   fn_authorized_organizations() admits an organization as ADMIN_ANCHOR only when the
--   caller has an explicit active row in it AND holds ORGANIZATIONS/READ there:
--
--     app_user(auth_user_id, status)            -> fn_caller_user_id() resolves the caller
--     user_role(user_id, organization_id,       -> makes that organization an anchor
--               role_id, interface_id, status)     CANDIDATE, and is the row
--                                                  fn_effective_interface_privileges
--                                                  joins on
--     role_interface_privilege(role_id,         -> the privileges themselves; the join is
--               interface_id, privilege_id,        rip.role_id = ur.role_id AND
--               effect='ALLOW', status)            rip.interface_id = ur.interface_id
--     role(role_code, organization_id,          -> a non-ADMIN role, org-scoped, naming
--          application_id, status)                  an application that IS provisioned to
--                                                   that organization; see the rule below
--
--   READ makes the organization an ADMIN_ANCHOR. CREATE is what OH-2 then requires at
--   that anchor. Both are granted on the SAME interface_id, because the grant join is
--   on (role_id, interface_id) — a privilege row on a different interface would be
--   invisible.
--
-- ⚠️ trg_protect_role_scope REFUSES AN ORGANIZATION-OWNED ROLE WITH NO PROVISIONED
--    APPLICATION, AND A NULL application_id IS THE WORST CASE, NOT AN EXEMPTION. The
--    rule, as recorded in supabase/migrations/20260927201000's header when it was
--    written against live: the trigger "refuses any organization-owned role whose
--    (organization_id, application_id) pair is not already present in
--    admin.organization_application with status true". A NULL application_id can never
--    be present in that table, so an org-scoped role naming no application is refused
--    outright — live says `Application  is not provisioned to organization N.` with the
--    application blank. An earlier version of this probe assumed the guard only fired
--    when BOTH columns were set; that assumption was wrong and cost a live run.
--
--    So the fixture DISCOVERS an application genuinely provisioned to each anchor
--    rather than dodging the rule, and resolves each tenant INDEPENDENTLY — the same
--    application is emphatically not provisioned everywhere. Measured on the PG17
--    fixture: ORG_A holds ROOT and MFIN, ORG_B holds MFIN and WFO and no ROOT at all,
--    and ROOT is the application that owns the ORGANIZATIONS interface.
--
-- ⚠️ THE SYNTHETIC CALLER IS DELIBERATELY NOT AN ADMINISTRATOR. fn_user_holds_admin_role
--    requires a role with role_code = 'ADMIN' AND organization_id IS NULL, held IN the
--    provider organization. The fixture role is none of those things, and CHECK 16
--    asserts fn_is_confirmed_administrator() = false under the simulated caller — so
--    checks 17-33 measure the tenant path and not the provider bypass.
--
-- Expected: 40 checks — 39 PASS, 0 FAIL, and exactly one INFO (check 15, which
-- reports the fixture provenance and asserts nothing by design).
--
-- ⚠️ IT WORKS ON A DATABASE WHERE app_user.auth_user_id IS FOREIGN-KEYED TO auth.users.
--    The synthetic insert is attempted first; if the schema refuses it, four existing
--    non-administrator identities are borrowed and their existing authorization is
--    switched off for the subtransaction, so they are blank slates by construction
--    rather than by luck. Check 15 reports which path ran, and check 36 proves the
--    switched-off rows came back.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

create temp table _oh2_probe (seq int, name text, expected text, actual text) on commit drop;

-- The pre-probe state of every table the fixture touches. Checks 35 and 36 compare
-- against this AFTER the unwind.
create temp table _oh2_baseline on commit drop as
select (select count(*) from admin.organization)               as organizations,
       (select count(*) from admin.app_user)                   as app_users,
       (select count(*) from admin.user_role)                  as user_roles,
       (select count(*) from admin.user_organization)          as user_organizations,
       (select count(*) from admin.role)                       as roles,
       (select count(*) from admin.role_interface_privilege)   as role_privileges,
       (select count(*) from admin.organization_application)   as organization_applications,
       (select count(*) from admin.role_application)           as role_applications,
       (select count(*) from admin.organization_role)          as organization_roles,
       -- ⚠️ organization_role IS WRITTEN BY THE FIXTURE, because
       --    fn_is_valid_user_role_assignment requires an active (organization, role)
       --    mapping. Its repository key is the pair itself — there is no surrogate
       --    column — so the digest is (organization_id, role_id, status), which detects an
       --    added row, a deleted row, and a change to any of the three.
       (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.r), ''))
        from (select oro.organization_id as k1, oro.role_id as k2,
                     oro.organization_id::text || ':' || oro.role_id::text || ':'
                       || oro.status::text as r
              from admin.organization_role oro) x)              as organization_role_digest,
       -- ⚠️ role_application IS WRITTEN BY THE FIXTURE TOO, since an organization-scoped
       --    role cannot be granted an interface until its application is associated with
       --    it. Business key (role_id, application_id) plus the mutable status column.
       (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.r), ''))
        from (select ra.role_id as k1, ra.application_id as k2,
                     ra.role_id::text || ':' || ra.application_id::text || ':'
                       || ra.status::text as r
              from admin.role_application ra) x)                as role_application_digest,
       -- ⚠️ A COUNT ALONE WOULD MISS A SWAP. These checksums notice a changed status
       --    or a re-pointed assignment even when the row count is identical.
       (select md5(coalesce(string_agg(x.r, '|' order by x.r), ''))
        from (select ur.user_role_id::text || ':' || ur.user_id::text || ':' || ur.role_id::text || ':'
                     || coalesce(ur.organization_id::text,'-') || ':' || ur.status::text as r
              from admin.user_role ur) x)                      as user_role_digest,
       -- ⚠️ is_primary IS PART OF THE DIGEST, NOT JUST status. The fixture no longer only
       --    ADDS membership rows — where a (user, organization) pair already exists it
       --    REUSES it, because admin.user_organization carries
       --    uq_user_organization_user_org on that pair live and a second row for it is a
       --    duplicate-key error rather than a second membership. Reuse means a real row is
       --    touched, so the digest has to be able to notice any authorization-relevant
       --    column that did not come back: the surrogate key (a reused row must keep its
       --    identity, and no new row may appear), the pair itself, is_primary — which
       --    decides which organization the user resolves into — and status.
       -- ⚠️ AND THE SURROGATE IS SERIALIZED AS ::text, WHICH IS WHY THIS SURVIVED THE
       --    TYPE CORRECTION. admin.user_organization.user_organization_id is a uuid live
       --    (default gen_random_uuid()), not the sequence-backed bigint every other
       --    surrogate in this schema uses. Rendering it as text — and ordering the
       --    aggregate by the composed row string x.r rather than by the key — means this
       --    digest assumes no numeric ordering and no key type at all. The PART 0 and
       --    check 36 expressions must stay character-for-character identical, or the
       --    check compares two different things.
       (select md5(coalesce(string_agg(x.r, '|' order by x.r), ''))
        from (select uo.user_organization_id::text || ':' || uo.user_id::text || ':'
                     || uo.organization_id::text || ':' || uo.is_primary::text || ':'
                     || uo.status::text as r
              from admin.user_organization uo) x)              as user_organization_digest,
       -- ⚠️ NO SURROGATE KEY IS ASSUMED HERE. admin.role_interface_privilege is keyed
       --    role_interface_privilege_id in the repository DDL, NOT id, and a probe that
       --    guesses the surrogate name fails at parse time on the real database. The
       --    digest is built from the table's UNIQUE business key
       --    (role_id, interface_id, privilege_id) plus the two mutable
       --    authorization-relevant columns, effect and status, so it depends on no
       --    surrogate at all and still detects an added row, a deleted row, or a change
       --    to any of the five. x.r is the final ORDER BY term so the aggregate stays
       --    deterministic even on a database where the unique constraint was skipped
       --    because duplicates already existed.
       (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.k3, x.r), ''))
        from (select rip.role_id      as k1,
                     rip.interface_id as k2,
                     rip.privilege_id as k3,
                     rip.role_id::text || ':' || rip.interface_id::text || ':'
                       || rip.privilege_id::text || ':' || coalesce(rip.effect, '-') || ':'
                       || rip.status::text as r
              from admin.role_interface_privilege rip) x)      as role_privilege_digest,
       -- ⚠️ THE FIXTURE MAY NOW WRITE organization_application, in the last-resort case
       --    where no application is provisioned to a chosen anchor at all. It is therefore
       --    digested like the rest rather than only counted, so a provisioning row that
       --    survived would be caught by content and not merely by cardinality. Its own
       --    surrogate key is deliberately not referenced — the digest uses the business
       --    key (organization_id, application_id) plus the mutable status column.
       (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.r), ''))
        from (select oa.organization_id as k1,
                     oa.application_id  as k2,
                     oa.organization_id::text || ':' || oa.application_id::text || ':'
                       || oa.status::text as r
              from admin.organization_application oa) x)      as organization_application_digest;

create or replace function pg_temp._oh2_try(p_sql text) returns text language plpgsql as $$
begin
  execute p_sql;
  return 'ACCEPT';
exception when others then
  return 'REJECT: ' || sqlerrm;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- THE ONE WAY THIS PROBE IS ALLOWED TO GIVE A CALLER A MEMBERSHIP.
--
-- ⚠️ admin.user_organization IS UNIQUE ON (user_id, organization_id). The live
--    constraint is uq_user_organization_user_org; it has no definition anywhere in this
--    repository (docs/FOUNDATION-DOMAIN-SCHEMA.md lists user_organization among the
--    tables that exist "live only — not in any migration"), so the probe does not
--    restate its shape from memory — it reads it out of the catalogue at run time and
--    reports it in check 15, and it is written so that it is correct whatever that
--    definition turns out to be. The one thing already proven about it is the thing that
--    matters: OH-2's live run refused a second row for a pair that already existed.
--
-- ⚠️ AND AN INACTIVE ROW STILL OCCUPIES THE PAIR. That is what broke the previous
--    version. The borrowed-identity fallback switched a caller's existing membership OFF
--    and then INSERTED a fresh one for the same pair — but switching a row off does not
--    vacate the unique key, so live answered
--    `duplicate key value violates unique constraint "uq_user_organization_user_org"`.
--
-- ⚠️ NOT `on conflict do nothing`. That would silently leave an existing INACTIVE row
--    inactive, and the probe would then run its behavioural section against a caller who
--    has no effective membership at all — every authorization check would be measuring a
--    graph the fixture believes it built and did not. Nor a blind `on conflict do update`,
--    which would overwrite whatever the real row said without anyone seeing it.
--
-- SO: LOOK FIRST, AND SAY WHICH HAPPENED.
--    missing pair  -> INSERT a new row (the unwind removes it)
--    inactive pair -> reactivate IN PLACE, changing status and nothing else
--    active pair   -> reuse it untouched
--    In all three the return value names the path taken and the original values found, so
--    checks 15 and 40 can tell a reused membership from an invented one instead of
--    assuming. is_primary is deliberately never written: the fixture does not need it,
--    a caller's primary organization is a real user-visible fact, and not writing it
--    keeps the probe clear of any separate one-primary-per-user rule the live schema may
--    carry. Restoration is by the subtransaction unwind, which check 36's digest — now
--    including is_primary — proves row by row.
-- ═══════════════════════════════════════════════════════════════════════════════
-- ⚠️ p_user_id IS admin.app_user.user_id — THE BIGINT, NEVER auth_user_id. The parameter
--    is declared bigint rather than text or anyx precisely so a uuid cannot reach it: a
--    caller that tries hands PostgreSQL a uuid for a bigint parameter and the call fails
--    to resolve at parse time, which is a compile error in the probe rather than a
--    22P02 halfway through fixture construction on a live database.
-- ⚠️ AND THE SURROGATE KEY IS NEVER A PREDICATE HERE, BECAUSE ITS TYPE IS NOT THE
--    PROBE'S TO ASSUME. An earlier version declared `v_id bigint` and did
--    `select uo.user_organization_id into v_id`, on the strength of every other
--    surrogate in this schema being a sequence-backed bigint. Live's is
--    `user_organization_id uuid default gen_random_uuid()`, so that assignment was an
--    I/O conversion of a uuid into a bigint and raised
--    `invalid input syntax for type bigint: "<the row's own key>"` before a single
--    byte had been written — which is why the failing step was "ensuring anchor caller
--    membership" even though no INSERT or UPDATE had run yet.
--
--    The fix is not to re-type the variable and guess again. THIS HELPER DOES NOT NEED
--    THE SURROGATE. Its whole subject is the membership PAIR — (user_id, organization_id)
--    is what uq_user_organization_user_org makes unique, what the caller asks about, and
--    what every branch below acts on. So the pair is the predicate for the lookup and for
--    the UPDATE, no surrogate is stored in any typed variable, and the helper is correct
--    whether that column is a uuid, a bigint or anything else a future migration makes it.
--
--    The key is still REPORTED — a reused row should be identifiable — but only as text,
--    for a human-readable message, never compared or assigned as an identity.
create or replace function pg_temp._oh2_membership(p_user_id bigint, p_organization_id bigint)
returns text language plpgsql as $$
declare
  v_rows   integer;
  v_status boolean;
  v_prim   boolean;
  -- ⚠️ NOT AN IDENTITY VARIABLE. admin.user_organization's surrogate key rendered for
  --    the disposition string and nothing else. It is never a predicate, never compared,
  --    and never converted to another type — ::text here is message formatting, not a
  --    surrogate conversion.
  v_membership_row_label text;
  v_state  text;
  v_msg    text;
begin
  if p_user_id is null or p_organization_id is null then
    raise exception 'OH2 PROBE FIXTURE: _oh2_membership called with a null user (%) or organization (%).', p_user_id, p_organization_id;
  end if;

  select count(*) into v_rows
  from admin.user_organization uo
  where uo.user_id = p_user_id and uo.organization_id = p_organization_id;

  -- ⚠️ MORE THAN ONE ROW FOR THE PAIR IS A REFUSAL, NOT A CHOICE. On any database
  --    carrying uq_user_organization_user_org this cannot happen. On one that does not,
  --    reactivating by the pair would touch every duplicate at once — so the fixture
  --    stops and says so rather than quietly changing more rows than it meant to.
  if v_rows > 1 then
    raise exception 'OH2 PROBE FIXTURE: admin.user_organization holds % rows for (user_id=%, organization_id=%). This database does not enforce uniqueness on that pair, and this fixture will not guess which row to reactivate.', v_rows, p_user_id, p_organization_id;
  end if;

  -- ⚠️ THE WRITES NAME THEMSELVES. v_step in the caller says "ensuring membership"; it
  --    cannot say whether the database refused an INSERT of a new pair or an UPDATE
  --    reactivating an existing one, and those reach different triggers. Each re-raises
  --    with its own prefix and the ORIGINAL SQLSTATE, so nothing is flattened to P0001.
  if v_rows = 0 then
    begin
      insert into admin.user_organization (user_id, organization_id, is_primary, status)
      values (p_user_id, p_organization_id, false, true);
    exception when others then
      v_state := sqlstate; v_msg := sqlerrm;
      raise exception using errcode = v_state,
        message = format('INSERT into admin.user_organization (user_id=%s, organization_id=%s, is_primary=false, status=true) failed: %s', p_user_id, p_organization_id, v_msg);
    end;
    return format('INSERTED (user %s @ org %s: no prior row for this pair)', p_user_id, p_organization_id);
  end if;

  select uo.status, uo.is_primary, uo.user_organization_id::text
    into v_status, v_prim, v_membership_row_label
  from admin.user_organization uo
  where uo.user_id = p_user_id and uo.organization_id = p_organization_id;

  if v_status is true then
    return format('REUSED (user %s @ org %s: row %s was already active, is_primary=%s, left untouched)',
                  p_user_id, p_organization_id, v_membership_row_label, v_prim);
  end if;

  begin
    update admin.user_organization uo
       set status = true
     where uo.user_id = p_user_id and uo.organization_id = p_organization_id;
  exception when others then
    v_state := sqlstate; v_msg := sqlerrm;
    raise exception using errcode = v_state,
      message = format('UPDATE admin.user_organization SET status=true WHERE (user_id=%s, organization_id=%s) [row %s] failed: %s', p_user_id, p_organization_id, coalesce(v_membership_row_label,'?'), v_msg);
  end;

  return format('REACTIVATED (user %s @ org %s: row %s was status=%s, is_primary=%s; only status changed)',
                p_user_id, p_organization_id, v_membership_row_label, coalesce(v_status::text, 'null'), v_prim);
end $$;

-- Become a given identity for the rest of this transaction, in both conventions.
-- Local PG fixtures resolve auth.uid() from test.uid; Supabase reads the claim GUCs.
--
-- ⚠️ THE JWT CLAIM IS THE ONE PLACE auth_user_id IS ALLOWED, AND THE ONLY THING ALLOWED
--    IN IT. request.jwt.claim.sub is what auth.uid() parses as a uuid and what
--    admin.fn_caller_user_id() then resolves BACK to a bigint app_user.user_id. Putting
--    app_user.user_id here would make auth.uid() fail to parse and fn_caller_user_id()
--    return null, so the probe would silently measure an unauthenticated caller. The parameter
--    is typed uuid so a bigint cannot be passed by mistake, and a null is refused rather
--    than quietly clearing the identity and leaving the next checks measuring nobody.
--
-- ⚠️ NO `set role authenticated`. The identity has to change without the ROLE changing:
--    the probe writes fixture rows as the owner, and switching role would put every
--    subsequent statement under RLS and turn authorization failures into permission
--    failures that read the same in the output.
create or replace function pg_temp._oh2_be(p_auth_user_id uuid) returns void language plpgsql as $$
begin
  if p_auth_user_id is null then
    raise exception 'OH2 PROBE FIXTURE: _oh2_be called with a null auth_user_id — the probe would then be measuring an unauthenticated caller rather than the one it meant to become.';
  end if;
  perform set_config('test.uid', p_auth_user_id::text, true);
  perform set_config('request.jwt.claim.sub', p_auth_user_id::text, true);
  perform set_config('request.jwt.claim.role', 'authenticated', true);
end $$;

do $probe$
declare
  v_sig    text := 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)';
  v_oid    oid;
  v_body   text;
  v_txt    text;
  v_n      integer;

  v_prefix   text := 'OH2FX';          -- every fixture organization code starts with this
  v_rolecode text := 'OH2FX_TENANT_ROLE';
  v_provider bigint;
  v_country  bigint;  v_state bigint;  v_city bigint;
  v_read bigint;   v_create bigint;
  -- resolved INDEPENDENTLY per tenant: the role's application and the ORGANIZATIONS
  -- interface the privilege rows and the user_role row all agree on.
  v_iface        bigint;  v_app        bigint;  v_app_tier   text;
  v_other_iface  bigint;  v_other_app  bigint;  v_other_tier text;
  v_provisioned_anchor bigint;  v_provisioned_other bigint;

  -- ═══════════════════════════════════════════════════════════════════════════
  -- FIXTURE IDENTITIES — TWO IDENTIFIERS PER CALLER, AND THEY ARE NOT THE SAME THING.
  --
  -- ⚠️ admin.app_user CARRIES BOTH, AND THEY ARE DIFFERENT TYPES WITH DIFFERENT JOBS:
  --      app_user.user_id       bigint  the AUTHORIZATION identity. Every relational row
  --                                     and every function that says "user" means this:
  --                                     user_organization.user_id, user_role.user_id,
  --                                     fn_is_valid_user_role_assignment's first argument,
  --                                     fn_user_holds_admin_role, pg_temp._oh2_membership.
  --      app_user.auth_user_id  uuid    the AUTHENTICATION identity. It has exactly one
  --                                     use in this probe: the value of
  --                                     request.jwt.claim.sub, which is what auth.uid()
  --                                     parses and what fn_caller_user_id() resolves back
  --                                     into a user_id. Nothing else ever receives it.
  --
  -- ⚠️ THE NAMES SAY WHICH IS WHICH, BECAUSE THE TYPES ALONE DID NOT. An earlier version
  --    of this fixture held `v_tenant_uid` (uuid) and `v_uid_tenant` (bigint) side by
  --    side — two names differing only in word order, for two identifiers that must never
  --    be swapped. Nothing caught the ambiguity at review; PostgreSQL would only catch it
  --    at run time, and a uuid assigned into a bigint is not a type error but an I/O
  --    conversion, reported as `invalid input syntax for type bigint: "<a uuid>"` from
  --    wherever the value happened to land. Every name now ends in either _user_id or
  --    _auth_user_id, and no variable of either kind is spelled any other way.
  --
  -- ⚠️ NEITHER IS EVER DERIVED FROM THE OTHER, AND NEITHER IS EVER CAST. Both are read
  --    in a single SELECT from the same admin.app_user row, per caller, independently —
  --    see the caller-discovery block. There is no ::text::bigint anywhere, in either
  --    direction, and check 40 asserts that each pair really does name one row.
  -- ═══════════════════════════════════════════════════════════════════════════
  v_tenant_user_id bigint;  v_tenant_auth_user_id uuid;
  v_member_user_id bigint;  v_member_auth_user_id uuid;
  v_zero_user_id   bigint;  v_zero_auth_user_id   uuid;
  v_other_user_id  bigint;  v_other_auth_user_id  uuid;
  -- proposed only: the uuids the synthetic path ATTEMPTS to insert. They become real
  -- identities only by being read back out of app_user above; on the borrowed path they
  -- are never used at all.
  v_try_tenant_auth uuid := gen_random_uuid();
  v_try_member_auth uuid := gen_random_uuid();
  v_try_zero_auth   uuid := gen_random_uuid();
  v_try_other_auth  uuid := gen_random_uuid();
  v_identity_source text;
  v_identity_proof  text;
  -- names the fixture stage in progress, so a live failure says WHERE and not only WHAT
  v_step text := 'not started';
  v_errstate text;      -- the SQLSTATE of the fixture failure, not only its message
  v_catalogue text;     -- live trigger/default/policy inventory, captured only on failure

  -- what actually happened to each caller's membership, and the arithmetic that proves
  -- no pair was ever duplicated
  v_mem_tenant   text;   v_mem_member text;   v_mem_other text;
  v_mem_before   bigint; v_mem_delta  bigint; v_mem_inserted integer;
  v_mem_log      text;   v_mem_state  text;   v_uo_constraint text;

  -- fixture topology
  v_anchor      bigint;   v_descendant bigint;   v_other_anchor bigint;
  v_tenant_root bigint;

  -- captured inside the subtransaction, read after it unwinds
  v_is_admin     text;
  v_scope        text;
  v_create_here  text;
  v_prov_res     text;   v_null_res    text;   v_member_res text;
  v_zero_res     text;   v_cross_res   text;   v_inact_res  text;   v_orph_res text;
  v_anchor_res   text;   v_desc_res    text;   v_dup_res    text;   v_second_res text;
  v_new_id     bigint;   v_new_code    text;   v_new_type   text;
  v_new_status boolean;  v_new_order   integer;
  v_new_parent bigint;   v_new_troot   bigint;
  v_oa_rows    bigint;   v_d1_rows     bigint;  v_order_dupes integer;
  v_role_shape text;   v_app_legit text;
  v_fx_user_id bigint;  v_fx_role bigint;  v_fx_app bigint;
  v_fx_module bigint; v_fx_iface bigint; v_validator boolean;
  v_sentinel   text := 'OH2_PROBE_FORCED_ROLLBACK';
  v_err        text;
  v_fixture    text;
begin
  v_oid := to_regprocedure(v_sig);

  -- ══ 1-7. THE OBJECT AND ITS POSTURE ══════════════════════════════════════
  insert into _oh2_probe values (1, 'The function exists',
    'present', case when v_oid is null then 'ABSENT' else 'present' end);

  insert into _oh2_probe values (2, 'Exactly the ten-argument signature, in schema admin, with no second overload',
    'exact',
    case when v_oid is null then 'n/a'
         when (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
               where n.nspname = 'admin' and p.proname = 'fn_create_descendant_organization') <> 1
           then 'MORE THAN ONE OVERLOAD'
         when (select coalesce(array_to_string(p.proargnames, ','), '') from pg_proc p where p.oid = v_oid)
              <> 'p_parent_organization_id,p_organization_code,p_organization_name,p_organization_type,p_country_id,p_state_id,p_city_id,p_time_zone,p_currency_code,p_currency_symbol'
           then 'ARGUMENT NAMES DIFFER'
         -- ⚠️ ARGUMENT TYPES VIA regtype, NOT regprocedure::text AND NOT
         --    pg_get_function_identity_arguments. The first renders without the schema
         --    prefix when admin is on the search_path; the second includes argument
         --    names. Both report a difference that does not exist.
         when (select array_to_string(p.proargtypes::oid[]::regtype[], ',') from pg_proc p where p.oid = v_oid)
              <> 'bigint,text,text,text,bigint,bigint,bigint,text,text,text'
           then 'ARGUMENT TYPES DIFFER: ' ||
                (select array_to_string(p.proargtypes::oid[]::regtype[], ',') from pg_proc p where p.oid = v_oid)
         when (select n.nspname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
               where p.oid = v_oid) <> 'admin'
           then 'NOT IN SCHEMA admin'
         else 'exact' end);

  insert into _oh2_probe values (3, 'Returns jsonb',
    'jsonb', coalesce((select format_type(p.prorettype, null) from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh2_probe values (4, 'Owner is postgres',
    'postgres', coalesce((select pg_get_userbyid(p.proowner) from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh2_probe values (5, 'SECURITY DEFINER',
    'definer',
    coalesce((select case when p.prosecdef then 'definer' else 'INVOKER' end from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh2_probe values (6, 'VOLATILE (it creates data)',
    'VOLATILE',
    coalesce((select case p.provolatile when 'v' then 'VOLATILE' when 's' then 'STABLE'
                                        when 'i' then 'IMMUTABLE' end
              from pg_proc p where p.oid = v_oid), 'n/a'));

  insert into _oh2_probe values (7, 'search_path is pinned to admin, pg_temp',
    'pinned',
    coalesce((select case when coalesce(array_to_string(p.proconfig, ','), '') ~ 'search_path=admin, pg_temp'
                          then 'pinned'
                     else 'NOT PINNED: ' || coalesce(array_to_string(p.proconfig, ','), '(none)') end
              from pg_proc p where p.oid = v_oid), 'n/a'));

  -- ══ 8-11. THE ACL ════════════════════════════════════════════════════════
  -- ⚠️ MEASURED WITH has_function_privilege, NOT READ OFF proacl. Supabase hands
  --    PUBLIC and service_role EXECUTE at CREATE time with no GRANT anywhere.
  insert into _oh2_probe values (8, 'PUBLIC cannot execute',
    'false', case when v_oid is null then 'n/a' else has_function_privilege('public', v_oid, 'EXECUTE')::text end);

  insert into _oh2_probe values (9, 'anon cannot execute',
    'false',
    case when v_oid is null then 'n/a' when to_regrole('anon') is null then 'n/a — role absent'
         else has_function_privilege('anon', v_oid, 'EXECUTE')::text end);

  insert into _oh2_probe values (10, 'service_role cannot execute',
    'false',
    case when v_oid is null then 'n/a' when to_regrole('service_role') is null then 'n/a — role absent'
         else has_function_privilege('service_role', v_oid, 'EXECUTE')::text end);

  insert into _oh2_probe values (11, 'authenticated CAN execute — the one intended grant',
    'true',
    case when v_oid is null then 'n/a' when to_regrole('authenticated') is null then 'n/a — role absent'
         else has_function_privilege('authenticated', v_oid, 'EXECUTE')::text end);

  -- ══ 12-13. THE SHAPE OF THE CONTRACT ═════════════════════════════════════
  select regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                        '--[^' || chr(10) || ']*', ' ', 'g')
    into v_body
  from pg_proc p where p.oid = v_oid;

  insert into _oh2_probe values (12, 'Caller identity is DERIVED, not supplied — and no provider, tenant, status or display_order argument exists',
    'derived',
    case when v_body is null then 'n/a'
         when v_body !~ '\mfn_caller_user_id\M' then 'CALLER NOT DERIVED'
         when (select coalesce(array_to_string(p.proargnames, ','), '') from pg_proc p where p.oid = v_oid)
              ~ '\mp_user|\mp_caller|\mp_provider|\mp_tenant|\mp_status|\mp_display_order|\mp_application'
           then 'FORBIDDEN ARGUMENT PRESENT'
         else 'derived' end);

  -- ⚠️ THE CHECK THAT KEEPS OH-2 USEFUL. If the privilege question is ever asked about
  --    the PARENT instead of the ANCHOR, tenant administrators silently lose descendant
  --    creation and OH-2 becomes an expensive alias for the RLS path it replaced.
  insert into _oh2_probe values (13, 'ORGANIZATIONS/CREATE is tested at the ANCHOR, never at the parent, and MEMBERSHIP scope is refused in the body',
    'anchor-based',
    case when v_body is null then 'n/a'
         when v_body !~ '\mfn_authorized_organizations\M' then 'DOES NOT CONSULT THE AUTHORIZED SCOPE'
         when v_body !~ '\mfn_has_interface_privilege_in_org\M' then 'DOES NOT TEST A PRIVILEGE'
         when v_body ~ 'fn_has_interface_privilege_in_org\s*\(\s*p_parent_organization_id'
           then 'TESTED AT THE PARENT — the hierarchy-blind question'
         when v_body !~ '\mv_anchor\M' then 'DOES NOT USE THE ANCHOR'
         when v_body !~ '\mMEMBERSHIP\M' then 'DOES NOT NAME THE MEMBERSHIP ARM'
         else 'anchor-based' end);

  -- ══ THE FIXTURE AND EVERY BEHAVIOURAL CHECK, IN ONE FORCED-UNWIND BLOCK ══
  -- ⚠️ plpgsql CANNOT ISSUE SAVEPOINT / ROLLBACK TO, but an exception block IS a
  --    subtransaction. Everything below — the synthetic users, the role, the privilege
  --    rows, the fixture organizations and every call to the real function — is created
  --    here, captured into variables, and then destroyed by a deliberate raise.
  --    plpgsql variables are not transactional, so the measurements survive and the
  --    rows do not.
  begin
    -- ⚠️ EVERY STAGE NAMES ITSELF. The fixture builds an authorization graph across nine
    --    D1 and platform tables, and when one of them refuses, the message that comes back
    --    is the database's — `Invalid user role assignment.`, a duplicate key, a type
    --    error — with nothing in it that says which stage was running. Checks 14 and 38
    --    report v_step alongside the error, so a live failure identifies the stage on the
    --    first run instead of costing a round trip to locate.
    v_step := 'discovering the provider, reference data, topology and applications';
    v_provider := admin.fn_provider_organization_id();

    -- ── reference data, discovered, never hardcoded ────────────────────────
    select o.country_id, o.state_id, o.city_id into v_country, v_state, v_city
    from admin.organization o where o.organization_id = v_provider;

    select privilege_id into v_read   from admin.privilege where privilege_code = 'READ'   and status = true limit 1;
    select privilege_id into v_create from admin.privilege where privilege_code = 'CREATE' and status = true limit 1;

    -- ── the anchor: a canonical tenant root that can legitimately own the role ──
    -- ⚠️ THE ANCHOR AND ITS APPLICATION ARE CHOSEN TOGETHER, because the role cannot
    --    exist without one. TIER 1 is a tenant root that effectively holds the very
    --    application owning an active ORGANIZATIONS interface: role and interface then
    --    belong to the same application, which is the coherent shape. Tier 1 is
    --    preferred for BOTH the anchor and the descendant requirement before anything
    --    weaker is considered.
    select o.organization_id, oa.application_id, ai.interface_id
      into v_anchor, v_app, v_iface
    from admin.organization o
    join admin.organization_application oa
      on oa.organization_id = o.organization_id and oa.status = true
    join admin.application a
      on a.application_id = oa.application_id and a.status = true
    join admin.application_interface ai
      on ai.application_id = a.application_id
     and ai.interface_code = 'ORGANIZATIONS' and ai.status = true
    join admin.application_module am
      on am.module_id = ai.module_id and am.application_id = ai.application_id
     and am.status = true
    where o.parent_organization_id = v_provider and o.status = true
      and admin.fn_effective_organization_application(o.organization_id, oa.application_id)
      and exists (select 1 from admin.organization c
                  where c.parent_organization_id = o.organization_id and c.status = true)
    order by o.organization_id, ai.interface_id
    limit 1;
    if v_anchor is not null then v_app_tier := 'tier 1: the ORGANIZATIONS interface''s own application, effectively entitled'; end if;

    -- Same, without insisting the tenant root already has an active child; one is
    -- created below if it does not.
    if v_anchor is null then
      select o.organization_id, oa.application_id, ai.interface_id
        into v_anchor, v_app, v_iface
      from admin.organization o
      join admin.organization_application oa
        on oa.organization_id = o.organization_id and oa.status = true
      join admin.application a
        on a.application_id = oa.application_id and a.status = true
      join admin.application_interface ai
        on ai.application_id = a.application_id
       and ai.interface_code = 'ORGANIZATIONS' and ai.status = true
    join admin.application_module am
      on am.module_id = ai.module_id and am.application_id = ai.application_id
     and am.status = true
      where o.parent_organization_id = v_provider and o.status = true
        and admin.fn_effective_organization_application(o.organization_id, oa.application_id)
      order by o.organization_id, ai.interface_id
      limit 1;
      if v_anchor is not null then v_app_tier := 'tier 1: the ORGANIZATIONS interface''s own application, effectively entitled'; end if;
    end if;

    -- ⚠️ THERE IS NO CROSS-APPLICATION TIER, AND THERE MUST NOT BE. An earlier version
    --    paired role.application_id = application A with an ORGANIZATIONS interface owned
    --    by application B, reasoning that fn_effective_interface_privileges' arm 1 joins
    --    only on (role_id, interface_id). The read path does — but the WRITE path does not:
    --    admin.role_interface_privilege carries trg_validate_role_interface_privilege,
    --    which refuses the row outright with `Interface % cannot be granted to role %.`
    --    A grant that cannot be written is not a cleverer fixture, it is a broken one.
    --
    -- ⚠️ TIER 2: PROVISION THE INTERFACE'S OWN APPLICATION, LEGITIMATELY. Where no
    --    tenant root already holds the application that owns ORGANIZATIONS, the fixture
    --    gives one that application rather than pairing across applications. The write
    --    is the shape M-H permits — an ACTIVE application, to a TENANT ROOT, which is its own
    --    entitlement ceiling — and fn_effective_organization_application is re-asked
    --    afterwards rather than assumed. An existing inactive pair is REACTIVATED, never
    --    duplicated, because M-H added a UNIQUE index on (organization_id, application_id).
    if v_anchor is null then
      select o.organization_id into v_anchor
      from admin.organization o
      where o.parent_organization_id = v_provider and o.status = true
        and exists (select 1 from admin.organization c
                    where c.parent_organization_id = o.organization_id and c.status = true)
      order by o.organization_id limit 1;
      if v_anchor is null then
        select o.organization_id into v_anchor
        from admin.organization o
        where o.parent_organization_id = v_provider and o.status = true
        order by o.organization_id limit 1;
      end if;
      if v_anchor is null then
        raise exception 'OH2 PROBE FIXTURE: no active tenant root exists beneath the provider. The hierarchy is not in a state this probe can test.';
      end if;

      select ai.interface_id, ai.application_id into v_iface, v_app
      from admin.application_interface ai
      join admin.application a on a.application_id = ai.application_id and a.status = true
      join admin.application_module am
        on am.module_id = ai.module_id and am.application_id = ai.application_id
       and am.status = true
      where ai.interface_code = 'ORGANIZATIONS' and ai.status = true
      order by ai.interface_id limit 1;
      if v_app is null then
        raise exception 'OH2 PROBE FIXTURE: no ACTIVE application owns an active ORGANIZATIONS interface. The privilege graph this probe needs cannot be built without inventing one, which it will not do.';
      end if;

      if exists (select 1 from admin.organization_application
                 where organization_id = v_anchor and application_id = v_app) then
        update admin.organization_application set status = true
        where organization_id = v_anchor and application_id = v_app;
      else
        insert into admin.organization_application (organization_id, application_id, status)
        values (v_anchor, v_app, true);
      end if;
      v_provisioned_anchor := v_app;
      v_app_tier := 'tier 2: the ORGANIZATIONS interface''s own application, provisioned to the tenant root inside the subtransaction';

      if not coalesce(admin.fn_effective_organization_application(v_anchor, v_app), false) then
        raise exception 'OH2 PROBE FIXTURE: application % was provisioned to tenant root % but fn_effective_organization_application still reports it as not entitled. The M-H ceiling forbids this pairing; the fixture will not force it.', v_app, v_anchor;
      end if;
    end if;

    if v_anchor is null or v_app is null or v_iface is null then
      raise exception 'OH2 PROBE FIXTURE: could not resolve an anchor (%), an application (%) and an ORGANIZATIONS interface (%) together.',
        coalesce(v_anchor::text,'NULL'), coalesce(v_app::text,'NULL'), coalesce(v_iface::text,'NULL');
    end if;

    v_tenant_root := admin.fn_tenant_root_organization_id(v_anchor);

    select o.organization_id into v_descendant
    from admin.organization o
    where o.parent_organization_id = v_anchor and o.status = true
    order by o.organization_id limit 1;

    if v_descendant is null then
      insert into admin.organization (organization_code, organization_name, organization_type,
                                      parent_organization_id, country_id, state_id, city_id,
                                      display_order, status)
      values (v_prefix || 'DESC', 'OH2 Fixture Descendant', 'OPERATING_ENTITY',
              v_anchor, v_country, v_state, v_city, 900, true)
      returning organization_id into v_descendant;
    end if;

    -- ── a SECOND canonical tenant, for the cross-tenant refusal ────────────
    select o.organization_id into v_other_anchor
    from admin.organization o
    where o.parent_organization_id = v_provider and o.status = true
      and o.organization_id <> v_anchor
    order by o.organization_id limit 1;

    if v_other_anchor is null then
      insert into admin.organization (organization_code, organization_name, organization_type,
                                      parent_organization_id, country_id, state_id, city_id,
                                      display_order, status)
      values (v_prefix || 'TEN2', 'OH2 Fixture Second Tenant', 'OPERATING_ENTITY',
              v_provider, v_country, v_state, v_city, 901, true)
      returning organization_id into v_other_anchor;
    end if;

    -- ⚠️ THE SECOND TENANT RESOLVES ITS OWN APPLICATION, AND ITS OWN INTERFACE. Assuming
    --    the anchor's application is provisioned here too is the assumption that broke
    --    this probe once already. Measured on the PG17 fixture: ORG_A holds ROOT and
    --    MFIN, ORG_B holds MFIN and WFO and no ROOT at all, and ROOT owns ORGANIZATIONS.
    --    The same two tiers apply, and there is no cross-application tier here either.
    select oa.application_id, ai.interface_id into v_other_app, v_other_iface
    from admin.organization_application oa
    join admin.application a on a.application_id = oa.application_id and a.status = true
    join admin.application_interface ai
      on ai.application_id = a.application_id
     and ai.interface_code = 'ORGANIZATIONS' and ai.status = true
    join admin.application_module am
      on am.module_id = ai.module_id and am.application_id = ai.application_id
     and am.status = true
    where oa.organization_id = v_other_anchor and oa.status = true
      and admin.fn_effective_organization_application(v_other_anchor, oa.application_id)
    order by oa.application_id, ai.interface_id limit 1;

    if v_other_app is not null then
      v_other_tier := 'tier 1';
    else
      v_other_app   := v_app;      -- the application that owns ORGANIZATIONS
      v_other_iface := v_iface;
      if exists (select 1 from admin.organization_application
                 where organization_id = v_other_anchor and application_id = v_other_app) then
        update admin.organization_application set status = true
        where organization_id = v_other_anchor and application_id = v_other_app;
      else
        insert into admin.organization_application (organization_id, application_id, status)
        values (v_other_anchor, v_other_app, true);
      end if;
      v_provisioned_other := v_other_app;
      v_other_tier := 'tier 2 (provisioned here)';
      if not coalesce(admin.fn_effective_organization_application(v_other_anchor, v_other_app), false) then
        raise exception 'OH2 PROBE FIXTURE: application % was provisioned to tenant root % but is still not effectively entitled. The fixture will not force it.', v_other_app, v_other_anchor;
      end if;
    end if;


    -- ── the callers ────────────────────────────────────────────────────────
    -- ⚠️ SYNTHETIC FIRST, BORROWED ONLY IF THE SCHEMA REFUSES. app_user.auth_user_id
    --    may carry a foreign key to auth.users on some deployments, in which case an
    --    invented uuid cannot be inserted. Rather than assume either way, the synthetic
    --    insert is attempted and the identities of existing non-administrator users are
    --    borrowed if it fails. Check 14 reports which path was taken, so the result is
    --    never ambiguous about what was actually exercised.
    v_step := 'creating or borrowing the four caller identities';
    begin
      insert into admin.app_user (auth_user_id, email, status) values
        (v_try_tenant_auth, 'oh2fx-tenant@probe.invalid', true),
        (v_try_member_auth, 'oh2fx-member@probe.invalid', true),
        (v_try_zero_auth,   'oh2fx-zero@probe.invalid',   true),
        (v_try_other_auth,  'oh2fx-other@probe.invalid',  true);

      -- ⚠️ BOTH IDENTIFIERS, READ BACK OUT OF THE ROW THAT WAS ACTUALLY WRITTEN. The
      --    uuids above are what the probe PROPOSED; user_id is assigned by the sequence
      --    and can only be known by reading. Each caller is looked up once, by the one
      --    thing that identifies it here — its fixture email — and both columns come back
      --    in the same SELECT from the same row, so neither identifier is derived from
      --    the other and no cast is involved in either direction.
      select u.user_id, u.auth_user_id into v_tenant_user_id, v_tenant_auth_user_id
      from admin.app_user u where u.email = 'oh2fx-tenant@probe.invalid';
      select u.user_id, u.auth_user_id into v_member_user_id, v_member_auth_user_id
      from admin.app_user u where u.email = 'oh2fx-member@probe.invalid';
      select u.user_id, u.auth_user_id into v_zero_user_id, v_zero_auth_user_id
      from admin.app_user u where u.email = 'oh2fx-zero@probe.invalid';
      select u.user_id, u.auth_user_id into v_other_user_id, v_other_auth_user_id
      from admin.app_user u where u.email = 'oh2fx-other@probe.invalid';

      v_identity_source := 'synthetic app_user rows';
    exception when others then
      -- ⚠️ BORROWED IDENTITIES ARE NEUTRALIZED BEFORE THEY ARE USED, NOT ASSUMED BLANK.
      --    Three of the four callers are defined by what they CANNOT do — the
      --    MEMBERSHIP-only caller, the zero-scope caller and the cross-tenant caller.
      --    Borrowing someone who already holds a role or a membership would hand them
      --    scope this probe never granted, and checks 19-21 would then be measuring
      --    that person's real access instead of the rule.
      --
      --    Requiring four users who happen to hold nothing would just move the
      --    accidental-fixture problem somewhere else, so instead every authorization
      --    row the four borrowed users hold is switched off FOR THE DURATION OF THIS
      --    SUBTRANSACTION. They become blank slates by construction, the probe grants
      --    exactly what it means to grant, and the unwind puts every row back —
      --    which check 36's content digest then proves, row by row.
      v_err := sqlerrm;

      -- ⚠️ THE FOUR ARE CHOSEN BY user_id, NOT BY auth_user_id. Candidate selection is an
      --    authorization question — who may be borrowed — so it is answered with the
      --    bigint, which is also what makes the ordering stable and what
      --    fn_user_holds_admin_role expects. The uuid is not involved in the choice.
      select a1, a2, a3, a4 into v_tenant_user_id, v_member_user_id, v_zero_user_id, v_other_user_id
      from (select (array_agg(u.user_id order by u.user_id))[1] as a1,
                   (array_agg(u.user_id order by u.user_id))[2] as a2,
                   (array_agg(u.user_id order by u.user_id))[3] as a3,
                   (array_agg(u.user_id order by u.user_id))[4] as a4
            from admin.app_user u
            where u.status = true and u.auth_user_id is not null
              and not admin.fn_user_holds_admin_role(u.user_id)) s;
      if v_tenant_user_id is null or v_member_user_id is null or v_zero_user_id is null or v_other_user_id is null then
        raise exception 'OH2 PROBE FIXTURE BLOCKED: synthetic app_user rows were refused (%), and fewer than four active non-administrator app_user identities exist to borrow instead.', v_err;
      end if;
      v_err := null;

      -- ⚠️ AND THEN BOTH IDENTIFIERS PER CALLER, FROM THAT CALLER'S OWN ROW, ONE SELECT
      --    EACH. The uuid is fetched ALONGSIDE the user_id rather than either being
      --    computed from the other, exactly as on the synthetic path above. This also has
      --    to happen before anything is switched off, because the neutralization below
      --    needs to know which (user, organization) pairs the fixture is about to need.
      select u.user_id, u.auth_user_id into v_tenant_user_id, v_tenant_auth_user_id
      from admin.app_user u where u.user_id = v_tenant_user_id;
      select u.user_id, u.auth_user_id into v_member_user_id, v_member_auth_user_id
      from admin.app_user u where u.user_id = v_member_user_id;
      select u.user_id, u.auth_user_id into v_zero_user_id, v_zero_auth_user_id
      from admin.app_user u where u.user_id = v_zero_user_id;
      select u.user_id, u.auth_user_id into v_other_user_id, v_other_auth_user_id
      from admin.app_user u where u.user_id = v_other_user_id;

      -- Role assignments can be neutralized wholesale: the fixture creates its own roles
      -- and its own assignments, so switching a borrowed user's existing user_role rows
      -- off collides with nothing it is about to write.
      update admin.user_role ur set status = false
      where ur.status = true
        and ur.user_id in (v_tenant_user_id, v_member_user_id, v_zero_user_id, v_other_user_id);

      -- ⚠️ MEMBERSHIPS ELSEWHERE ONLY — NEVER THE PAIR THE FIXTURE NEEDS. This is the
      --    line that produced the live duplicate key. The previous version switched off
      --    EVERY membership these four users held, including the very (user, organization)
      --    pairs the fixture then tried to INSERT — and an inactive row still occupies its
      --    unique key, so live refused the insert outright. Disabling a row and then
      --    inserting another one for the same pair is not a reversible fixture, it is a
      --    constraint violation waiting for a database that has the constraint.
      --
      --    So the pairs the fixture needs are left exactly as they are and handed to
      --    pg_temp._oh2_membership, which reactivates or reuses them in place. Only
      --    memberships in OTHER organizations are neutralized — which is all that was
      --    ever needed, because what makes the MEMBERSHIP-only, zero-scope and
      --    cross-tenant callers meaningful is that they hold nothing ANYWHERE ELSE.
      --    The zero-scope caller keeps no membership at all, here or below.
      update admin.user_organization uo set status = false
      where uo.status = true
        and ( (uo.user_id = v_tenant_user_id and uo.organization_id is distinct from v_anchor)
           or (uo.user_id = v_member_user_id and uo.organization_id is distinct from v_anchor)
           or (uo.user_id = v_other_user_id  and uo.organization_id is distinct from v_other_anchor)
           or (uo.user_id = v_zero_user_id) );

      v_identity_source := 'borrowed four non-administrator identities; their roles, and their memberships in organizations OTHER than the ones this fixture needs, switched off for the subtransaction (synthetic app_user refused)';
    end;

    -- ══ BOTH IDENTIFIERS, PROVEN TO NAME ONE ROW, BEFORE ANYTHING USES THEM ══
    -- ⚠️ THE PAIRING IS ASSERTED, NOT ASSUMED. Each caller now carries a bigint and a
    --    uuid that were read together — but "read together" is a property of the code
    --    above, and this is the fixture that will hand one of them to an authorization
    --    table and the other to a JWT claim. So the pairing is checked directly against
    --    admin.app_user: user_id and auth_user_id must be the SAME ROW, for all four. If
    --    a rename or a copy-paste ever crosses two callers' identifiers, this raises here,
    --    by name, instead of surfacing as a 22P02 from wherever the wrong value landed.
    --    The same four conditions are re-asserted after the fixture is built, as part of
    --    check 40, so the guarantee is reported and not only enforced.
    v_step := 'verifying each caller''s user_id and auth_user_id name the same app_user row';
    select string_agg(t.who, ', ' order by t.who) into v_txt
    from (values
            ('tenant',     v_tenant_user_id, v_tenant_auth_user_id),
            ('member',     v_member_user_id, v_member_auth_user_id),
            ('zero-scope', v_zero_user_id,   v_zero_auth_user_id),
            ('cross-tenant', v_other_user_id, v_other_auth_user_id)
         ) as t(who, uid_, auth_)
    where t.uid_ is null or t.auth_ is null
       or not exists (select 1 from admin.app_user au
                      where au.user_id = t.uid_ and au.auth_user_id = t.auth_);
    if v_txt is not null then
      raise exception 'OH2 PROBE FIXTURE: the identity pair does not resolve to one admin.app_user row for: %. (tenant user_id=%, auth=%; member user_id=%, auth=%; zero user_id=%, auth=%; cross-tenant user_id=%, auth=%). A bigint app_user.user_id and a uuid app_user.auth_user_id are different identifiers and this fixture will not proceed with them crossed.',
        v_txt,
        coalesce(v_tenant_user_id::text,'NULL'), coalesce(v_tenant_auth_user_id::text,'NULL'),
        coalesce(v_member_user_id::text,'NULL'), coalesce(v_member_auth_user_id::text,'NULL'),
        coalesce(v_zero_user_id::text,'NULL'),   coalesce(v_zero_auth_user_id::text,'NULL'),
        coalesce(v_other_user_id::text,'NULL'),  coalesce(v_other_auth_user_id::text,'NULL');
    end if;

    -- ⚠️ BOTH IDENTIFIERS REPORTED, SIDE BY SIDE, FOR EVERY CALLER. Check 15 carries
    --    this verbatim. When a live run goes wrong the first question is always "which
    --    number was that", and a provenance line that prints only one of the two makes
    --    that unanswerable. The bigint is labelled app_user.user_id and the uuid is
    --    labelled auth_user_id, in that order, everywhere — and this is the ONLY check
    --    that prints an auth_user_id at all; no other check treats one as an identity.
    v_identity_proof := format(
      'identifiers — tenant: app_user.user_id=%s auth_user_id=%s | membership-only: app_user.user_id=%s auth_user_id=%s | zero-scope: app_user.user_id=%s auth_user_id=%s | cross-tenant: app_user.user_id=%s auth_user_id=%s',
      coalesce(v_tenant_user_id::text,'NULL'), coalesce(v_tenant_auth_user_id::text,'NULL'),
      coalesce(v_member_user_id::text,'NULL'), coalesce(v_member_auth_user_id::text,'NULL'),
      coalesce(v_zero_user_id::text,'NULL'),   coalesce(v_zero_auth_user_id::text,'NULL'),
      coalesce(v_other_user_id::text,'NULL'),  coalesce(v_other_auth_user_id::text,'NULL'));

    -- The count the membership arithmetic in check 40 is measured against, and the live
    -- definition of the constraint that forced all of this, read out of the catalogue
    -- rather than restated from the repository — which does not contain it.
    select count(*) into v_mem_before from admin.user_organization;
    select coalesce(string_agg(c.conname || ' ' || pg_get_constraintdef(c.oid), '; ' order by c.conname), '(no unique constraint on admin.user_organization)')
      into v_uo_constraint
    from pg_constraint c
    where c.conrelid = 'admin.user_organization'::regclass and c.contype in ('u','p','x');

    -- ⚠️ ONE v_step PER STATEMENT, NOT PER STAGE. A stage-level marker narrowed the
    --    last live failure to nine writes across seven tables, which is not an answer.
    --    Each write below names itself, so the next run reports the exact statement.
    v_step := 'building anchor role row (insert admin.role)';
    -- ── the role: non-ADMIN, org-scoped, naming a provisioned application ──
    -- ⚠️ THE APPLICATION IS NAMED AND IS GENUINELY PROVISIONED, which is what
    --    trg_protect_role_scope demands of any organization-owned role. role_code is a
    --    fixture-only string, organization_id is a TENANT organization and never the
    --    provider, and application_id is what was discovered above — so this role cannot
    --    satisfy fn_user_holds_admin_role, which needs role_code 'ADMIN' AND
    --    organization_id IS NULL AND membership in the provider organization.
    insert into admin.role (role_code, role_name, organization_id, application_id, status)
    values (v_rolecode, 'OH2 Fixture Tenant Role', v_anchor, v_app, true);

    -- ⚠️ THE ROLE MUST BE ASSOCIATED WITH THE APPLICATION BEFORE ITS INTERFACES CAN BE
    --    GRANTED. This row is what the previous version was missing, and its absence is
    --    what produced `Interface % cannot be granted to role %.` on live. It is exactly
    --    the shape fn_complete_organization_onboarding uses at every signup:
    --    role_application first, then role_interface_privilege restricted to that
    --    application's own interfaces.
    -- ⚠️ admin.fn_is_valid_user_role_assignment WANTS THE WHOLE GRAPH, NOT JUST THE
    --    PRIVILEGE CHAIN. Its ordinary-assignment arm requires an active
    --    user_organization for (user, organization) AND an active organization_role for
    --    (organization, role), on top of organization_application, role_application and
    --    the ALLOW privilege row. An earlier version treated the user_role row itself as
    --    enough to establish the anchor; live disagreed with `Invalid user role
    --    assignment.` Audited against the validator, exactly two edges were missing:
    --    user_organization and organization_role. Both are added here.
    -- ⚠️ ENSURED, NOT INSERTED — independently for each of the three callers that needs
    --    one. See pg_temp._oh2_membership: the pair may already exist, active or inactive,
    --    and inserting a second row for it is what live refused.
    v_step := 'ensuring anchor caller membership (admin.user_organization)';
    v_mem_tenant := pg_temp._oh2_membership(v_tenant_user_id, v_anchor);

    v_step := 'building anchor organization_role row';
    insert into admin.organization_role (organization_id, role_id, status)
    select v_anchor, r.role_id, true from admin.role r where r.role_code = v_rolecode;

    v_step := 'building anchor role_application row';
    insert into admin.role_application (role_id, application_id, status)
    select r.role_id, v_app, true from admin.role r where r.role_code = v_rolecode;

    -- ⚠️ READ AND CREATE AS TWO STATEMENTS, NOT ONE UNION. They were a single INSERT
    --    producing two rows, which means a failure on either reports the same position.
    --    Split, the step says which privilege row the database refused. Same two rows,
    --    same values, same trigger firing once per row.
    v_step := 'building anchor READ role_interface_privilege row';
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select r.role_id, v_iface, v_read, 'ALLOW', true
    from admin.role r where r.role_code = v_rolecode;

    v_step := 'building anchor CREATE role_interface_privilege row';
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select r.role_id, v_iface, v_create, 'ALLOW', true
    from admin.role r where r.role_code = v_rolecode;

    -- The user_role row is BOTH the anchor candidate and the grant join row. The
    -- application_id / module_id / interface_id triple mirrors what
    -- fn_complete_organization_onboarding writes, so the assignment is the shape
    -- production creates rather than a minimal one that merely happens to join.
    -- ⚠️ ASK THE VALIDATOR DIRECTLY, BEFORE THE INSERT. The live trigger answers a bare
    --    `Invalid user role assignment.` with no indication of which of its fifteen
    --    prerequisites failed, which is what made the last live run expensive to read.
    --    This asks admin.fn_is_valid_user_role_assignment with the exact tuple about to
    --    be written and, when it says no, names the edges that are actually missing.
    v_step := 'resolving the anchor user_role tuple';
    select u.user_id, r.role_id, ai.application_id, ai.module_id, ai.interface_id
      into v_fx_user_id, v_fx_role, v_fx_app, v_fx_module, v_fx_iface
    from admin.app_user u, admin.role r, admin.application_interface ai
    where u.user_id = v_tenant_user_id and r.role_code = v_rolecode and ai.interface_id = v_iface;

    v_step := 'validating the anchor user_role tuple (fn_is_valid_user_role_assignment)';
    v_validator := coalesce(admin.fn_is_valid_user_role_assignment(
                     v_fx_user_id, v_fx_role, v_anchor, v_fx_app, v_fx_module, v_fx_iface), false);

    if not v_validator then
      raise exception 'OH2 PROBE FIXTURE: fn_is_valid_user_role_assignment(%, %, %, %, %, %) returned false. Missing prerequisite(s): %.',
        v_fx_user_id, v_fx_role, v_anchor, v_fx_app, v_fx_module, v_fx_iface,
        coalesce((select string_agg(e.what, '; ') from (
          select 'module_id is NULL (the ORGANIZATIONS interface carries no module)' as what where v_fx_module is null
          union all select 'no active app_user'          where not exists (select 1 from admin.app_user au where au.user_id = v_fx_user_id and au.status = true)
          union all select 'no active role'              where not exists (select 1 from admin.role r2 where r2.role_id = v_fx_role and r2.status = true)
          union all select 'application/module/interface tuple is not active and consistent'
            where not exists (select 1 from admin.application_interface ai2
                              join admin.application_module am2 on am2.module_id = ai2.module_id
                                                              and am2.application_id = ai2.application_id and am2.status = true
                              join admin.application a2 on a2.application_id = ai2.application_id and a2.status = true
                              where ai2.interface_id = v_fx_iface and ai2.module_id = v_fx_module
                                and ai2.application_id = v_fx_app and ai2.status = true)
          union all select 'no active user_organization for (user, anchor)'
            where not exists (select 1 from admin.user_organization uo
                              where uo.user_id = v_fx_user_id and uo.organization_id = v_anchor and uo.status = true)
          union all select 'no active organization_role for (anchor, role)'
            where not exists (select 1 from admin.organization_role oro
                              where oro.organization_id = v_anchor and oro.role_id = v_fx_role and oro.status = true)
          union all select 'no active organization_application for (anchor, application)'
            where not exists (select 1 from admin.organization_application oa
                              where oa.organization_id = v_anchor and oa.application_id = v_fx_app and oa.status = true)
          union all select 'no active role_application for (role, application)'
            where not exists (select 1 from admin.role_application ra
                              where ra.role_id = v_fx_role and ra.application_id = v_fx_app and ra.status = true)
          union all select 'no active ALLOW role_interface_privilege for (role, interface)'
            where not exists (select 1 from admin.role_interface_privilege rip
                              where rip.role_id = v_fx_role and rip.interface_id = v_fx_iface
                                and rip.status = true and rip.effect = 'ALLOW')
          union all select 'the role is an ADMIN role, which this arm forbids'
            where exists (select 1 from admin.role r3 where r3.role_id = v_fx_role and r3.role_code = 'ADMIN')
        ) e), '(the validator refused but every edge this probe knows about is present)');
    end if;

    v_step := 'inserting the anchor user_role row';
    insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select u.user_id, r.role_id, v_anchor, ai.application_id, ai.module_id, ai.interface_id, true
    from admin.app_user u, admin.role r, admin.application_interface ai
    where u.user_id = v_tenant_user_id and r.role_code = v_rolecode and ai.interface_id = v_iface;

    -- The cross-tenant caller writes the same seven rows against its own tenant, so it
    -- gets the same per-statement markers rather than a second stage-level one.
    v_step := 'building cross-tenant role row (insert admin.role)';
    -- the cross-tenant caller: same shape, its OWN anchor and its OWN application
    insert into admin.role (role_code, role_name, organization_id, application_id, status)
    values (v_rolecode || '_2', 'OH2 Fixture Other Tenant Role', v_other_anchor, v_other_app, true);

    -- ⚠️ THE SAME interface_id ON BOTH ROWS, AND IT IS THIS TENANT'S. The privilege
    --    join is rip.interface_id = ur.interface_id, so an ORGANIZATIONS interface
    --    borrowed from the other tenant's application would silently grant nothing.
    -- The cross-tenant caller needs the identical graph in ITS OWN tenant; the role is
    -- separate from the anchor's, never reused across organizations.
    -- Its own membership decision, made independently of the anchor caller's: this pair
    -- may exist where the other did not, or the other way round.
    v_step := 'ensuring cross-tenant caller membership (admin.user_organization)';
    v_mem_other := pg_temp._oh2_membership(v_other_user_id, v_other_anchor);

    v_step := 'building cross-tenant organization_role row';
    insert into admin.organization_role (organization_id, role_id, status)
    select v_other_anchor, r.role_id, true from admin.role r where r.role_code = v_rolecode || '_2';

    v_step := 'building cross-tenant role_application row';
    insert into admin.role_application (role_id, application_id, status)
    select r.role_id, v_other_app, true from admin.role r where r.role_code = v_rolecode || '_2';

    v_step := 'building cross-tenant READ role_interface_privilege row';
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select r.role_id, v_other_iface, v_read, 'ALLOW', true
    from admin.role r where r.role_code = v_rolecode || '_2';

    v_step := 'building cross-tenant CREATE role_interface_privilege row';
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select r.role_id, v_other_iface, v_create, 'ALLOW', true
    from admin.role r where r.role_code = v_rolecode || '_2';

    v_step := 'inserting the cross-tenant user_role row';
    insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select u.user_id, r.role_id, v_other_anchor, ai.application_id, ai.module_id, ai.interface_id, true
    from admin.app_user u, admin.role r, admin.application_interface ai
    where u.user_id = v_other_user_id and r.role_code = v_rolecode || '_2' and ai.interface_id = v_other_iface;

    v_step := 'ensuring membership-only caller membership (admin.user_organization)';
    -- the MEMBERSHIP-only caller: a membership row and no privilege at all
    v_mem_member := pg_temp._oh2_membership(v_member_user_id, v_anchor);

    -- ⚠️ THE ZERO-SCOPE CALLER IS NEVER GIVEN A user_organization ROW. Check 20 exists to
    --    show that a caller with nothing is refused, so handing this one a membership —
    --    even an inactive one — would quietly turn it into a second MEMBERSHIP-only case
    --    and check 20 would stop testing what its name says. _oh2_membership is not
    --    called for it, and check 40 asserts it holds no active membership anywhere.

    -- How each of the three memberships came about, and the arithmetic that proves none
    -- of them was a duplicate: the table may only have grown by the number of pairs that
    -- genuinely did not exist. Reuse and reactivation must add nothing.
    select count(*) - v_mem_before into v_mem_delta from admin.user_organization;
    v_mem_inserted := (case when v_mem_tenant like 'INSERTED%' then 1 else 0 end)
                    + (case when v_mem_member like 'INSERTED%' then 1 else 0 end)
                    + (case when v_mem_other  like 'INSERTED%' then 1 else 0 end);
    v_mem_log := format('memberships — anchor caller: %s | membership-only caller: %s | cross-tenant caller: %s | zero-scope caller: none by construction | rows added %s, inserts %s | live uniqueness: %s',
                        coalesce(v_mem_tenant, 'NOT ATTEMPTED'),
                        coalesce(v_mem_member, 'NOT ATTEMPTED'),
                        coalesce(v_mem_other,  'NOT ATTEMPTED'),
                        coalesce(v_mem_delta::text, '?'), coalesce(v_mem_inserted::text, '?'),
                        coalesce(v_uo_constraint, '(unread)'));

    -- ⚠️ FIXTURE SCAFFOLDING IS BUILT AS THE PROBE'S OWN IDENTITY, BEFORE THE SWITCH.
    --    Checks 24 and 25 need an inactive parent and an orphan parent to REFUSE to
    --    create under; those two organizations are scenery, not behaviour. Creating them
    --    while impersonating a synthetic caller would run admin.organization's write path
    --    — its triggers included — under an identity that exists only inside this
    --    subtransaction, which is how a fixture ends up reporting a live object's
    --    behaviour as a probe failure. They are written here, plainly, and only the
    --    fn_create_descendant_organization calls against them happen as the caller.
    v_step := 'creating the inactive-parent and orphan-parent scaffolding';
    insert into admin.organization (organization_code, organization_name, organization_type,
                                    parent_organization_id, country_id, state_id, city_id,
                                    display_order, status)
    values (v_prefix || 'INACT', 'Inactive Parent', 'OPERATING_ENTITY',
            v_anchor, v_country, v_state, v_city, 990, false);
    -- ⚠️ OH-4 MAKES THIS ROW UNWRITABLE, AND THE FIXTURE STEPS AROUND ITS GUARD ON
    --    PURPOSE. 20260927201500 closes the canonical root invariant on INSERT: only the
    --    designated provider may be created without a parent. Check 25 tests that OH-2
    --    REFUSES a parent that is not connected to the canonical hierarchy — and such
    --    parents are historical rows that exist live today, written before D1-1 rewired
    --    onboarding. After OH-4 the only way to manufacture one is to disable OH-4's
    --    trigger for this single statement.
    --
    --    It does not weaken anything: the pair is symmetric, it is inside this probe's
    --    own forced-unwind subtransaction, and the row disappears with everything else.
    --    The complementary assertion — that a rootless INSERT is now refused — lives in
    --    organization_root_invariant_verify.sql check 8, not here.
    -- ⚠️ CONDITIONAL, SO THIS PROBE STILL RUNS WITHOUT OH-4. A bare disable errors when
    --    the trigger is absent, which would make OH-2's probe depend on a later migration.
    if exists (select 1 from pg_trigger t where t.tgrelid = 'admin.organization'::regclass
                 and t.tgname = 'trg_enforce_organization_root_invariant') then
      execute 'alter table admin.organization disable trigger trg_enforce_organization_root_invariant';
    end if;
    insert into admin.organization (organization_code, organization_name, organization_type,
                                    parent_organization_id, country_id, state_id, city_id,
                                    display_order, status)
    values (v_prefix || 'ORPH', 'Orphan Root', 'OPERATING_ENTITY',
            null, v_country, v_state, v_city, 991, true);
    if exists (select 1 from pg_trigger t where t.tgrelid = 'admin.organization'::regclass
                 and t.tgname = 'trg_enforce_organization_root_invariant') then
      execute 'alter table admin.organization enable trigger trg_enforce_organization_root_invariant';
    end if;

    -- ══ 14-16. FIXTURE READINESS, ASSERTED ════════════════════════════════
    -- ⚠️ THE ONLY PLACE AN auth_user_id IS USED. From here the session IS that caller:
    --    request.jwt.claim.sub carries the uuid, auth.uid() parses it, and
    --    fn_caller_user_id() resolves it back to the bigint the fixture rows were written
    --    with. Check 40 asserts those two are the same app_user row.
    v_step := 'becoming the tenant caller and reading its effective scope';
    perform pg_temp._oh2_be(v_tenant_auth_user_id);

    select s.scope_source into v_scope
    from admin.fn_authorized_organizations() s where s.organization_id = v_anchor;
    v_create_here := coalesce(
      admin.fn_has_interface_privilege_in_org(v_anchor, array['ORGANIZATIONS'], 'CREATE')::text, 'NULL');
    v_is_admin := coalesce(admin.fn_is_confirmed_administrator()::text, 'NULL');
    v_fixture := format('anchor %s (app %s, iface %s, %s), descendant %s, other tenant %s (app %s, %s), identities: %s; %s; %s',
                        v_anchor, v_app, v_iface, v_app_tier, v_descendant,
                        v_other_anchor, v_other_app, v_other_tier, v_identity_source,
                        coalesce(v_identity_proof, 'identifiers — NOT RECORDED'),
                        coalesce(v_mem_log, 'memberships — NOT RECORDED'));

    -- Captured here, asserted after the unwind by checks 39 and 40.
    select case
             when r.role_id is null then 'ROLE MISSING'
             when r.role_code = 'ADMIN' then 'ROLE CODE IS ADMIN'
             when r.organization_id is null then 'ROLE IS NOT ORGANIZATION-SCOPED'
             when r.organization_id = v_provider then 'ROLE BELONGS TO THE PROVIDER'
             when r.application_id is null then 'ROLE NAMES NO APPLICATION'
             else 'non-ADMIN, org-scoped, application named' end
      into v_role_shape
    from admin.role r where r.role_code = v_rolecode;

    -- ⚠️ SIX SEPARATE CONDITIONS, AND THE THIRD IS THE ONE LIVE TAUGHT US. The
    --    ORGANIZATIONS interface must BELONG to the role's own application; a grant that
    --    crosses applications is refused at write time by
    --    trg_validate_role_interface_privilege, so a fixture that appeared to work with a
    --    borrowed interface was never a valid graph at all.
    select case
             when not exists (select 1 from admin.organization_application oa
                              where oa.organization_id = v_anchor and oa.application_id = v_app
                                and oa.status = true)
               then 'NOT PROVISIONED'
             when not coalesce(admin.fn_effective_organization_application(v_anchor, v_app), false)
               then 'PROVISIONED BUT NOT EFFECTIVELY ENTITLED'
             when not exists (select 1 from admin.application_interface ai
                              where ai.interface_id = v_iface and ai.application_id = v_app
                                and ai.status = true)
               then 'THE ORGANIZATIONS INTERFACE BELONGS TO A DIFFERENT APPLICATION'
             when not exists (select 1 from admin.role_application ra
                              join admin.role r on r.role_id = ra.role_id
                              where r.role_code = v_rolecode and ra.application_id = v_app
                                and ra.status = true)
               then 'THE ROLE IS NOT ASSOCIATED WITH THAT APPLICATION'
             when not exists (select 1 from admin.role_interface_privilege rip
                              join admin.role r on r.role_id = rip.role_id
                              where r.role_code = v_rolecode and rip.interface_id = v_iface)
               then 'PRIVILEGE ROWS ARE ON A DIFFERENT INTERFACE'
             when not exists (select 1 from admin.user_role ur
                              join admin.role r on r.role_id = ur.role_id
                              where r.role_code = v_rolecode and ur.interface_id = v_iface)
               then 'THE ASSIGNMENT IS ON A DIFFERENT INTERFACE'
             when not coalesce(admin.fn_has_interface_privilege_in_org(v_anchor, array['ORGANIZATIONS'], 'READ'), false)
               then 'READ DOES NOT EVALUATE TRUE AT THE ANCHOR'
             when not coalesce(admin.fn_has_interface_privilege_in_org(v_anchor, array['ORGANIZATIONS'], 'CREATE'), false)
               then 'CREATE DOES NOT EVALUATE TRUE AT THE ANCHOR'
             when not exists (select 1 from admin.user_organization uo
                              join admin.app_user u on u.user_id = uo.user_id
                              where u.user_id = v_tenant_user_id and uo.organization_id = v_anchor
                                and uo.status = true)
               then 'THE CALLER HAS NO ACTIVE user_organization AT THE ANCHOR'
             when not exists (select 1 from admin.organization_role oro
                              join admin.role r on r.role_id = oro.role_id
                              where r.role_code = v_rolecode and oro.organization_id = v_anchor
                                and oro.status = true)
               then 'THE ROLE IS NOT MAPPED TO THE ANCHOR BY organization_role'
             when not exists (select 1 from admin.user_role ur
                              join admin.role r on r.role_id = ur.role_id
                              where r.role_code = v_rolecode
                                and ur.application_id = v_app and ur.module_id is not null
                                and ur.interface_id = v_iface and ur.status = true)
               then 'THE ASSIGNMENT DOES NOT CARRY THE SAME APPLICATION/MODULE/INTERFACE'
             when not coalesce(v_validator, false)
               then 'fn_is_valid_user_role_assignment REFUSED THE TUPLE'
             -- ⚠️ THE TWO IDENTIFIERS, RE-ASSERTED AFTER THE WHOLE FIXTURE IS BUILT.
             --    The pairing was already checked before anything used it; this proves it
             --    still holds of the values the behavioural section actually ran with, and
             --    it is what turns "we were careful about bigint versus uuid" into a PASS
             --    line rather than a claim in a comment. Each caller's bigint user_id and
             --    uuid auth_user_id must resolve to ONE admin.app_user row.
             when not exists (select 1 from admin.app_user au
                              where au.user_id = v_tenant_user_id
                                and au.auth_user_id = v_tenant_auth_user_id)
               then 'THE TENANT CALLER''S user_id AND auth_user_id DO NOT NAME THE SAME app_user ROW'
             when not exists (select 1 from admin.app_user au
                              where au.user_id = v_member_user_id
                                and au.auth_user_id = v_member_auth_user_id)
               then 'THE MEMBERSHIP-ONLY CALLER''S user_id AND auth_user_id DO NOT NAME THE SAME app_user ROW'
             when not exists (select 1 from admin.app_user au
                              where au.user_id = v_zero_user_id
                                and au.auth_user_id = v_zero_auth_user_id)
               then 'THE ZERO-SCOPE CALLER''S user_id AND auth_user_id DO NOT NAME THE SAME app_user ROW'
             when not exists (select 1 from admin.app_user au
                              where au.user_id = v_other_user_id
                                and au.auth_user_id = v_other_auth_user_id)
               then 'THE CROSS-TENANT CALLER''S user_id AND auth_user_id DO NOT NAME THE SAME app_user ROW'
             -- ⚠️ AND THE ROUND TRIP ITSELF. This cascade is evaluated while the session
             --    IS the tenant caller, so the platform's own resolution of the JWT claim
             --    must land on the very bigint the fixture rows were written with. If
             --    request.jwt.claim.sub ever received an app_user.user_id, auth.uid()
             --    would fail to parse it and this would report NONE — which is the
             --    difference between "the caller has no authority" and "there is no
             --    caller", two failures that otherwise read identically in checks 17-33.
             when coalesce(admin.fn_caller_user_id()::text, 'NONE') is distinct from v_tenant_user_id::text
               then 'THE SESSION RESOLVES TO CALLER ' || coalesce(admin.fn_caller_user_id()::text, 'NONE')
                    || ' BUT THE FIXTURE WAS BUILT FOR app_user.user_id ' || coalesce(v_tenant_user_id::text, 'NULL')
                    || ' — request.jwt.claim.sub AND app_user.user_id HAVE COME APART'
             -- ⚠️ THE MEMBERSHIP ARITHMETIC, ASSERTED RATHER THAN REPORTED. Which path
             --    each caller took — inserted, reactivated, reused — legitimately differs
             --    between databases, so it is recorded in check 15 and cannot be asserted
             --    against a fixed value. What CAN be asserted, and is the property the
             --    live constraint punishes, is that the table grew by exactly the number
             --    of pairs that genuinely did not exist. A reused or reactivated pair must
             --    add nothing; if the row count moved further than the inserts account
             --    for, a pair was duplicated and the fixture is not reversible.
             when v_mem_tenant is null or v_mem_member is null or v_mem_other is null
               then 'A MEMBERSHIP DISPOSITION WAS NOT RECORDED — ONE OF THE THREE CALLERS NEVER WENT THROUGH _oh2_membership'
             when v_mem_delta is distinct from v_mem_inserted::bigint
               then format('user_organization GREW BY %s ROW(S) BUT ONLY %s WERE INSERTS — A PAIR WAS DUPLICATED OR A ROW APPEARED FROM SOMEWHERE ELSE',
                           coalesce(v_mem_delta::text, '?'), coalesce(v_mem_inserted::text, '?'))
             when (select count(*) from admin.user_organization uo
                   where uo.user_id = v_tenant_user_id and uo.organization_id = v_anchor
                     and uo.status = true) <> 1
               then 'THE ANCHOR CALLER DOES NOT HOLD EXACTLY ONE ACTIVE MEMBERSHIP AT THE ANCHOR'
             when (select count(*) from admin.user_organization uo
                   where uo.user_id = v_member_user_id and uo.organization_id = v_anchor
                     and uo.status = true) <> 1
               then 'THE MEMBERSHIP-ONLY CALLER DOES NOT HOLD EXACTLY ONE ACTIVE MEMBERSHIP AT THE ANCHOR'
             when (select count(*) from admin.user_organization uo
                   where uo.user_id = v_other_user_id and uo.organization_id = v_other_anchor
                     and uo.status = true) <> 1
               then 'THE CROSS-TENANT CALLER DOES NOT HOLD EXACTLY ONE ACTIVE MEMBERSHIP AT ITS OWN ANCHOR'
             -- The zero-scope caller is the control. If it has a membership anywhere,
             -- check 20 is no longer testing a caller with no scope.
             when exists (select 1 from admin.user_organization uo
                          where uo.user_id = v_zero_user_id and uo.status = true)
               then 'THE ZERO-SCOPE CALLER HOLDS AN ACTIVE MEMBERSHIP — IT WAS SUPPOSED TO HOLD NOTHING'
             else 'whole graph valid, validator true, READ and CREATE both effective, memberships ensured without duplication, identities paired' end
      into v_app_legit;

    v_step := 'exercising fn_create_descendant_organization as the tenant caller';
    -- ══ 17-33. THE BEHAVIOURAL CHECKS, AS REAL CALLERS ════════════════════
    v_prov_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_provider, v_prefix || 'PROV', 'Provider Child', v_country, v_state, v_city));

    v_null_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(null,%L,%L,null,%s,%s,%s,null,null,null)',
      v_prefix || 'NULL', 'Null Parent', v_country, v_state, v_city));

    -- under the ANCHOR, with the code offered padded and lower-case
    v_anchor_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,%L,%s,%s,%s,%L,%L,%L)',
      v_anchor, '  ' || lower(v_prefix) || 'a  ', '  Anchor Child  ', 'operating_entity',
      v_country, v_state, v_city, 'America/Chicago', 'USD', '$'));

    select o.organization_id, o.organization_code, o.organization_type, o.status,
           o.display_order, o.parent_organization_id,
           admin.fn_tenant_root_organization_id(o.organization_id)
      into v_new_id, v_new_code, v_new_type, v_new_status,
           v_new_order, v_new_parent, v_new_troot
    from admin.organization o where o.organization_code = upper(v_prefix || 'A');

    -- ⚠️ THE GAP OH-2 EXISTS TO CLOSE. The caller holds NO row on this descendant, so
    --    fn_has_interface_privilege_in_org would answer false there. It succeeds only
    --    because authority is taken from the anchor the subtree hangs off.
    v_desc_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_descendant, v_prefix || 'B', 'Descendant Child', v_country, v_state, v_city));

    v_dup_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_anchor, lower(v_prefix || 'A'), 'Duplicate Attempt', v_country, v_state, v_city));

    v_second_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_anchor, v_prefix || 'A2', 'Second Child', v_country, v_state, v_city));

    select count(*) into v_order_dupes from (
      select o.display_order from admin.organization o
      where o.parent_organization_id = v_anchor group by o.display_order having count(*) > 1) d;

    -- an INACTIVE parent — the row itself was created above, as the probe's own identity
    v_inact_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      (select organization_id from admin.organization where organization_code = v_prefix || 'INACT'),
      v_prefix || 'INACTKID', 'Under Inactive', v_country, v_state, v_city));

    -- an ORPHAN subtree, outside the canonical hierarchy entirely — likewise pre-created
    v_orph_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      (select organization_id from admin.organization where organization_code = v_prefix || 'ORPH'),
      v_prefix || 'ORPHKID', 'Under Orphan', v_country, v_state, v_city));

    -- nothing provisioned, no D1 row, for the organization that WAS created
    select count(*) into v_oa_rows from admin.organization_application where organization_id = v_new_id;
    select (select count(*) from admin.user_organization where organization_id = v_new_id)
         + (select count(*) from admin.user_role         where organization_id = v_new_id)
         + (select count(*) from admin.organization_role where organization_id = v_new_id)
      into v_d1_rows;

    v_step := 'exercising fn_create_descendant_organization as the other three callers';
    -- ── the other three callers ────────────────────────────────────────────
    perform pg_temp._oh2_be(v_member_auth_user_id);
    -- ⚠️ VISIBILITY IS NOT AUTHORITY. This caller CAN see the anchor — it is in their
    --    scope as MEMBERSHIP. If this ever ACCEPTs, every plain member of every tenant
    --    can grow the hierarchy.
    v_member_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_anchor, v_prefix || 'MEMBER', 'Member Attempt', v_country, v_state, v_city));

    perform pg_temp._oh2_be(v_zero_auth_user_id);
    v_zero_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_anchor, v_prefix || 'ZERO', 'Zero Scope Attempt', v_country, v_state, v_city));

    perform pg_temp._oh2_be(v_other_auth_user_id);
    -- The foreign caller administers their own tenant perfectly well; that must confer
    -- nothing here.
    v_cross_res := pg_temp._oh2_try(format(
      'select admin.fn_create_descendant_organization(%s,%L,%L,null,%s,%s,%s,null,null,null)',
      v_anchor, v_prefix || 'XTEN', 'Cross Tenant Attempt', v_country, v_state, v_city));

    -- ⚠️ FORCE THE UNWIND. Everything above is captured in variables, which survive;
    --    every row created above does not. Checks 34-36 measure exactly that.
    raise exception '%', v_sentinel;
  exception when others then
    if sqlerrm <> v_sentinel then
      -- ⚠️ THE SQLSTATE, NOT ONLY THE MESSAGE. 22P02 (invalid text representation),
      --    23505 (unique violation) and P0001 (a validator's own raise) are three
      --    different kinds of problem that the message alone does not separate.
      get stacked diagnostics v_errstate = returned_sqlstate;
      v_err := sqlerrm;
    end if;
  end;

  -- ══ 14-16. FIXTURE READINESS ═════════════════════════════════════════════
  -- ══ ON FAILURE ONLY: THE LIVE CATALOGUE FOR THE TABLES THE FIXTURE WRITES ══
  -- ⚠️ THE PROBE ASKS THE DATABASE WHAT IS ON THESE TABLES, INSTEAD OF SOMEBODY
  --    GUESSING FROM THE REPOSITORY. Most of the write-time machinery on the D1
  --    authorization graph has no definition in this repository at all — every live
  --    failure so far has come from an object that exists only in the catalogue
  --    (fn_protect_role_scope, fn_validate_role_interface_privilege,
  --    fn_is_valid_user_role_assignment, uq_user_organization_user_org). So when the
  --    fixture fails, this reports every enabled non-internal trigger on the seven
  --    tables it writes, the identity-shaped columns and their TYPES, any default,
  --    generated, policy or CHECK expression that mentions an identity or a cast, and
  --    the full definition of any trigger function whose body matches. It runs ONLY on
  --    failure, so a passing run's output is unchanged.
  if v_err is not null then
    with tbl as (
      select c.oid, c.relname::text as tname
      from pg_class c join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = 'admin'
        and c.relname in ('role','organization_role','organization_application',
                          'role_application','role_interface_privilege',
                          'user_organization','user_role','app_user','organization')
    ),
    trg as (
      select t.tname, tg.tgname::text as tgname, tg.tgfoid,
             t.tname || '.' || tg.tgname || ' '
               || case when (tg.tgtype::int & 2) > 0 then 'BEFORE' else 'AFTER' end || ' '
               || array_to_string(array_remove(array[
                    case when (tg.tgtype::int &  4) > 0 then 'INSERT' end,
                    case when (tg.tgtype::int &  8) > 0 then 'DELETE' end,
                    case when (tg.tgtype::int & 16) > 0 then 'UPDATE' end], null), '/')
               || ' -> ' || np.nspname || '.' || p.proname
               || ' [' || coalesce(nullif(array_to_string(array_remove(array[
                    case when p.prosrc ~* 'auth[.]uid[ ]*[(]'   then 'auth.uid()' end,
                    case when p.prosrc ~* 'request[.]jwt'       then 'request.jwt' end,
                    case when p.prosrc ~* 'current_setting'     then 'current_setting' end,
                    case when p.prosrc ~* '\mauth_user_id\M'    then 'auth_user_id' end,
                    case when p.prosrc ~* 'bigint'              then 'bigint' end,
                    case when p.prosrc ~* '\mfn_caller_user_id\M' then 'fn_caller_user_id' end,
                    case when p.prosrc ~* '\mapp_user\M'        then 'app_user' end], null), ','), ''), 'no identity tokens')
               || ']' as line
      from tbl t
      join pg_trigger tg on tg.tgrelid = t.oid and not tg.tgisinternal and tg.tgenabled <> 'D'
      join pg_proc p on p.oid = tg.tgfoid
      join pg_namespace np on np.oid = p.pronamespace
    ),
    cols as (
      select t.tname || '.' || a.attname || ' ' || format_type(a.atttypid, a.atttypmod)
             || coalesce(' default ' || pg_get_expr(ad.adbin, ad.adrelid), '') as line
      from tbl t
      join pg_attribute a on a.attrelid = t.oid and a.attnum > 0 and not a.attisdropped
      left join pg_attrdef ad on ad.adrelid = a.attrelid and ad.adnum = a.attnum
      where a.attname ~* '(user|_by|auth|actor|owner)'
         or a.attgenerated <> ''
         or pg_get_expr(ad.adbin, ad.adrelid) ~* 'current_setting|auth|jwt|bigint'
    ),
    pol as (
      select t.tname || ' POLICY ' || pol.polname || ' ' || coalesce(pg_get_expr(pol.polqual, pol.polrelid), '-')
             || ' / ' || coalesce(pg_get_expr(pol.polwithcheck, pol.polrelid), '-') as line
      from tbl t join pg_policy pol on pol.polrelid = t.oid
    ),
    chk as (
      select t.tname || ' CHECK ' || con.conname || ' ' || pg_get_constraintdef(con.oid) as line
      from tbl t join pg_constraint con on con.conrelid = t.oid and con.contype = 'c'
    ),
    bodies as (
      select distinct left(pg_get_functiondef(tg.tgfoid), 3000) as line
      from trg tg
      join pg_proc p on p.oid = tg.tgfoid
      where p.prosrc ~* 'auth[.]uid[ ]*[(]|request[.]jwt|current_setting|\mauth_user_id\M|\mfn_caller_user_id\M'
    )
    select 'TRIGGERS: '  || coalesce((select string_agg(line, ' ;; ' order by line) from trg),  '(none)')
        || ' || IDENTITY COLUMNS: ' || coalesce((select string_agg(line, ' ;; ' order by line) from cols), '(none)')
        || ' || POLICIES: ' || coalesce((select string_agg(line, ' ;; ' order by line) from pol),  '(none)')
        || ' || CHECKS: '   || coalesce((select string_agg(line, ' ;; ' order by line) from chk),  '(none)')
        || ' || MATCHING TRIGGER FUNCTION BODIES: '
        || coalesce((select string_agg(line, ' ;;;; ' order by line) from bodies), '(none matched an identity token)')
      into v_catalogue;
  end if;

  insert into _oh2_probe values (14, 'A non-administrator tenant caller with ADMIN_ANCHOR scope and ORGANIZATIONS/CREATE was CONSTRUCTED for the behavioural section',
    'ADMIN_ANCHOR + CREATE',
    case when v_err is not null then 'FIXTURE FAILED at step "' || coalesce(v_step, 'unknown') || '" [SQLSTATE '
           || coalesce(v_errstate, '?') || ']: ' || v_err
           || '  ||  LIVE CATALOGUE FOR THE TABLES THIS FIXTURE WRITES: ' || coalesce(v_catalogue, '(not captured)')
         when v_scope is distinct from 'ADMIN_ANCHOR'
           then 'SCOPE IS ' || coalesce(v_scope, 'NONE') || ' — ' || coalesce(v_fixture, '')
         when v_create_here is distinct from 'true'
           then 'CREATE AT ANCHOR IS ' || v_create_here
         else 'ADMIN_ANCHOR + CREATE' end);

  insert into _oh2_probe values (15, 'Fixture provenance (INFO by design — reported, never asserted): the identities and topology 17-33 ran against',
    'reported', coalesce(v_fixture, 'n/a'));

  -- ⚠️ THE CHECK THAT KEEPS 17-33 HONEST. A fixture caller who accidentally became a
  --    Platform Administrator would pass every creation check through the PROVIDER arm
  --    and prove nothing about tenant authority.
  insert into _oh2_probe values (16, 'The constructed caller is NOT a confirmed Platform Administrator — so 17-33 measure the tenant path, not the provider bypass',
    'false', coalesce(v_is_admin, 'n/a'));

  -- ══ 17-33. BEHAVIOUR ═════════════════════════════════════════════════════
  insert into _oh2_probe values (17, 'The PROVIDER cannot be the parent — OH-2 can never mint a tenant root',
    'rejects: cannot be the parent here', coalesce(v_prov_res, 'n/a'));

  insert into _oh2_probe values (18, 'A NULL parent is refused',
    'rejects: A parent organization is required', coalesce(v_null_res, 'n/a'));

  insert into _oh2_probe values (19, 'MEMBERSHIP-only scope is refused — visibility is not authority',
    'rejects: not authorized to create organizations under', coalesce(v_member_res, 'n/a'));

  insert into _oh2_probe values (20, 'A caller with no scope at all is refused',
    'rejects: not authorized to administer organization', coalesce(v_zero_res, 'n/a'));

  insert into _oh2_probe values (21, 'A caller authorized in ANOTHER tenant cannot create in this one',
    'rejects: not authorized to administer organization', coalesce(v_cross_res, 'n/a'));

  insert into _oh2_probe values (22, 'The authorized tenant caller CAN create under the anchor they administer',
    'ACCEPT', coalesce(v_anchor_res, 'n/a'));

  insert into _oh2_probe values (23, 'And under a DESCENDANT they administer only through the subtree — the gap OH-2 closes',
    'ACCEPT', coalesce(v_desc_res, 'n/a'));

  insert into _oh2_probe values (24, 'An INACTIVE parent is refused',
    'rejects: does not exist or is not active', coalesce(v_inact_res, 'n/a'));

  insert into _oh2_probe values (25, 'A non-canonical ORPHAN parent is refused',
    'rejects: not connected to the canonical provider hierarchy', coalesce(v_orph_res, 'n/a'));

  insert into _oh2_probe values (26, 'The created organization resolves to the SAME tenant as its parent, and its parent is the one requested',
    'same tenant',
    case when v_new_id is null then 'NOT CREATED'
         when v_new_parent is distinct from v_anchor
           then format('PARENT IS %s, REQUESTED %s', coalesce(v_new_parent::text,'NULL'), v_anchor)
         when v_new_troot is distinct from v_tenant_root
           then format('TENANT ROOT IS %s, PARENT''S IS %s', coalesce(v_new_troot::text,'NULL'), coalesce(v_tenant_root::text,'NULL'))
         when v_new_troot is null then 'TENANT ROOT IS NULL'
         else 'same tenant' end);

  insert into _oh2_probe values (27, 'organization_code is normalized with upper(btrim()) — it was offered padded and lower-case',
    upper(v_prefix || 'A'), coalesce(v_new_code, 'NOT CREATED'));

  insert into _oh2_probe values (28, 'status is forced active — the caller cannot ask for anything else',
    'true', coalesce(v_new_status::text, 'NOT CREATED'));

  -- ⚠️ WRITTEN, NOT DEFAULTED. M-G's primitive accepts p_organization_type and omits
  --    the column from its INSERT, so the value silently comes from the column default.
  --    OH-2 writes it; the argument was passed lower-case, so this also proves the
  --    normalization ran.
  insert into _oh2_probe values (29, 'organization_type is written explicitly and normalized, not left to the column default',
    'OPERATING_ENTITY', coalesce(v_new_type, 'NOT CREATED'));

  insert into _oh2_probe values (30, 'No application provisioning happened for the created organization',
    '0 rows', coalesce(v_oa_rows::text, 'n/a') || ' rows');

  insert into _oh2_probe values (31, 'No D1-owned membership, role or organization_role row was created for it',
    '0 rows', coalesce(v_d1_rows::text, 'n/a') || ' rows');

  insert into _oh2_probe values (32, 'A duplicate code is refused, including when offered in a different case',
    'rejects: already in use', coalesce(v_dup_res, 'n/a'));

  insert into _oh2_probe values (33, 'A second child is accepted and display_order does not collide among the parent''s children',
    'accepted, no collision',
    case when v_second_res is null then 'n/a'
         when v_second_res <> 'ACCEPT' then 'SECOND CHILD REFUSED: ' || v_second_res
         when coalesce(v_order_dupes, 0) <> 0 then format('%s COLLIDING display_order VALUE(S)', v_order_dupes)
         else 'accepted, no collision' end);

  -- ══ 34-36. CLEANUP, MEASURED RATHER THAN ASSUMED ═════════════════════════
  select count(*) into v_n from admin.organization where organization_code like v_prefix || '%';
  insert into _oh2_probe values (34, 'Zero OH-2 fixture ORGANIZATIONS survived the unwind',
    '0 surviving', v_n::text || ' surviving');

  -- ⚠️ THE D1 TABLES THE FIXTURE WROTE, CHECKED BY NAME. These are the rows whose
  --    survival would be a real problem, so they are looked for specifically rather
  --    than inferred from a count.
  select (select count(*) from admin.role where role_code like v_rolecode || '%')
       + (select count(*) from admin.app_user where email like 'oh2fx-%@probe.invalid')
       + (select count(*) from admin.role_interface_privilege rip
          join admin.role r on r.role_id = rip.role_id where r.role_code like v_rolecode || '%')
       + (select count(*) from admin.user_role ur
          join admin.role r on r.role_id = ur.role_id where r.role_code like v_rolecode || '%')
       + (select count(*) from admin.role_application ra
          join admin.role r on r.role_id = ra.role_id where r.role_code like v_rolecode || '%')
       + (select count(*) from admin.organization_role oro
          join admin.role r on r.role_id = oro.role_id where r.role_code like v_rolecode || '%')
       -- ⚠️ MEMBERSHIP ROWS ARE NAMED HERE, NOT LEFT TO THE FOREIGN KEY. On the synthetic
       --    path the fixture may create user_organization rows, and their only tie to the
       --    fixture is the app_user they point at. Counting them explicitly means a
       --    surviving membership is reported as a surviving membership rather than
       --    inferred from the app_user line above — and on the borrowed path this is
       --    correctly zero, because there the fixture inserts no row it did not have to:
       --    an existing pair is reused or reactivated in place and restored by the unwind,
       --    which is check 36's job to prove.
       + (select count(*) from admin.user_organization uo
          join admin.app_user u on u.user_id = uo.user_id
          where u.email like 'oh2fx-%@probe.invalid')
       + (select count(*) from admin.user_organization uo
          join admin.organization o on o.organization_id = uo.organization_id
          where o.organization_code like v_prefix || '%')
    into v_n;
  insert into _oh2_probe values (35, 'Zero synthetic AUTHORIZATION rows survived — role, privileges, assignments, memberships, app_user',
    '0 surviving', v_n::text || ' surviving');

  -- ⚠️ AND NO REAL USER'S ASSIGNMENTS MOVED. Counts alone would miss a changed status
  --    or a re-pointed row, so each table is also compared by content digest against
  --    the pre-probe baseline.
  select string_agg(t.label, ', ') into v_txt
  from _oh2_baseline b,
       lateral (values
         ('organization rows',      b.organizations::text,             (select count(*)::text from admin.organization)),
         ('app_user rows',          b.app_users::text,                 (select count(*)::text from admin.app_user)),
         ('user_role rows',         b.user_roles::text,                (select count(*)::text from admin.user_role)),
         ('user_organization rows', b.user_organizations::text,        (select count(*)::text from admin.user_organization)),
         ('role rows',              b.roles::text,                     (select count(*)::text from admin.role)),
         ('role privilege rows',    b.role_privileges::text,           (select count(*)::text from admin.role_interface_privilege)),
         ('organization_application rows', b.organization_applications::text, (select count(*)::text from admin.organization_application)),
         ('user_role content',      b.user_role_digest,
            (select md5(coalesce(string_agg(x.r, '|' order by x.r), ''))
             from (select ur.user_role_id::text || ':' || ur.user_id::text || ':' || ur.role_id::text || ':'
                          || coalesce(ur.organization_id::text,'-') || ':' || ur.status::text as r
                   from admin.user_role ur) x)),
         -- Identical to the PART 0 expression, is_primary included — see the note there on
         -- why a reusing fixture has to digest more than status. If these two expressions
         -- ever diverge, check 36 compares two different things.
         ('user_organization content', b.user_organization_digest,
            (select md5(coalesce(string_agg(x.r, '|' order by x.r), ''))
             from (select uo.user_organization_id::text || ':' || uo.user_id::text || ':'
                          || uo.organization_id::text || ':' || uo.is_primary::text || ':'
                          || uo.status::text as r
                   from admin.user_organization uo) x)),
         -- Same business-key digest as PART 0 — see the note there on why no surrogate
         -- key is referenced. The two expressions must stay identical or check 36
         -- compares two different things and reports a difference that is its own.
         ('role_application rows',  b.role_applications::text,         (select count(*)::text from admin.role_application)),
         ('organization_role rows',  b.organization_roles::text,        (select count(*)::text from admin.organization_role)),
         ('organization_role content', b.organization_role_digest,
            (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.r), ''))
             from (select oro.organization_id as k1, oro.role_id as k2,
                          oro.organization_id::text || ':' || oro.role_id::text || ':'
                            || oro.status::text as r
                   from admin.organization_role oro) x)),
         ('role_application content', b.role_application_digest,
            (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.r), ''))
             from (select ra.role_id as k1, ra.application_id as k2,
                          ra.role_id::text || ':' || ra.application_id::text || ':'
                            || ra.status::text as r
                   from admin.role_application ra) x)),
         ('organization_application content', b.organization_application_digest,
            (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.r), ''))
             from (select oa.organization_id as k1,
                          oa.application_id  as k2,
                          oa.organization_id::text || ':' || oa.application_id::text || ':'
                            || oa.status::text as r
                   from admin.organization_application oa) x)),
         ('role privilege content', b.role_privilege_digest,
            (select md5(coalesce(string_agg(x.r, '|' order by x.k1, x.k2, x.k3, x.r), ''))
             from (select rip.role_id      as k1,
                          rip.interface_id as k2,
                          rip.privilege_id as k3,
                          rip.role_id::text || ':' || rip.interface_id::text || ':'
                            || rip.privilege_id::text || ':' || coalesce(rip.effect, '-') || ':'
                            || rip.status::text as r
                   from admin.role_interface_privilege rip) x))
       ) as t(label, before_, after_)
  where t.before_ is distinct from t.after_;
  insert into _oh2_probe values (36, 'Every table the fixture wrote is back to its pre-probe row count AND content digest — no real user''s assignments changed',
    'unchanged', coalesce('CHANGED: ' || v_txt, 'unchanged'));

  -- ══ 37-38. COUNTERFACTUALS ═══════════════════════════════════════════════
  -- ⚠️ A PROBE THAT CANNOT FAIL CERTIFIES NOTHING.
  insert into _oh2_probe values (37, 'Counterfactual: the ACL mechanism CAN report true — checks 8-10 are not a constant false',
    'true',
    case when v_oid is null then 'n/a' else has_function_privilege('postgres', v_oid, 'EXECUTE')::text end);

  -- ⚠️ THE FIXTURE MUST BE LEGITIMATE, NOT MERELY EFFECTIVE. These two assert that
  --    the role the behavioural checks ran under is the shape production would accept,
  --    and that its application really is provisioned and effectively entitled at the
  --    anchor rather than smuggled past trg_protect_role_scope.
  insert into _oh2_probe values (39, 'The fixture role is non-ADMIN, organization-scoped, not the provider''s, and names an application',
    'non-ADMIN, org-scoped, application named', coalesce(v_role_shape, 'n/a'));

  insert into _oh2_probe values (40, 'The whole assignment graph is valid: membership, organization_role, organization_application, role_application, one application/module/interface tuple, ALLOW privileges, fn_is_valid_user_role_assignment itself returns true; every membership was reused, reactivated or inserted without ever duplicating a (user, organization) pair; and every caller''s bigint app_user.user_id and uuid auth_user_id name the same row, with the JWT claim resolving back to that same user_id',
    'whole graph valid, validator true, READ and CREATE both effective, memberships ensured without duplication, identities paired', coalesce(v_app_legit, 'n/a'));

  insert into _oh2_probe values (38, 'Counterfactual: the fixture block completed without an unexpected error — 17-33 are not all passing because everything failed',
    'no unexpected error',
    case when v_err is not null then 'UNEXPECTED ERROR at step "' || coalesce(v_step, 'unknown') || '" [SQLSTATE ' || coalesce(v_errstate, '?') || ']: ' || v_err
         when v_anchor_res is null then 'THE BLOCK NEVER RAN'
         else 'no unexpected error' end);
end
$probe$;

select p.seq,
       case when p.actual = p.expected then 'PASS'
            when p.seq = 15 and p.expected = 'reported' then 'INFO'
            when p.actual like 'n/a%' then 'INFO'
            when p.expected like 'rejects: %'
             and p.actual like 'REJECT%'
             and position(substring(p.expected from 10) in p.actual) > 0 then 'PASS'
            else 'FAIL' end as verdict,
       p.name as check, p.expected, p.actual
from _oh2_probe p order by p.seq;

rollback;

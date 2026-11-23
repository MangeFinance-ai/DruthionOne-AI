-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927200500  —  admin function ACL normalization  (M-D)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS FIXES
--   20260913190000_harden_druthion_client_acl.sql enforced three invariants over a
--   SWEEP of every function in a schema:
--     I1  no function is executable by PUBLIC
--     I2  no function is executable by anon (one named exception)
--     I3  authenticated keeps EXECUTE unless explicitly excepted
--   All three are pinned to `nspname = 'admin'` — six times in PART 7 alone.
--   20260926100000_foundation_domain_schemas.sql performs ZERO
--   `ALTER FUNCTION … SET SCHEMA` moves, so every `admin` function was CREATED fresh
--   there and never passed under that sweep. A schema-scoped invariant that silently
--   narrows to the empty set is worse than no invariant: a green result is
--   indistinguishable from a real pass.
--
--   ⚠️ `ALTER DEFAULT PRIVILEGES` CANNOT SUBTRACT PostgreSQL's built-in PUBLIC EXECUTE.
--      It accumulates grants on top of the built-in default — proved four ways in
--      20260913190000. Schema admin's defaults (20260926100000:150-152) grant
--      service_role EXECUTE on routines, which MATERIALISES the ACL and writes the
--      built-in PUBLIC entry out explicitly as `=X/postgres`. That is why every
--      function below reads `=X/postgres postgres=X/postgres service_role=X/postgres`
--      rather than the NULL you would expect. The PUBLIC grant is real and revocable.
--
-- THE TRAP THIS MIGRATION IS SHAPED AROUND
--   ⚠️ NOT ONE FUNCTION BELOW HAS AN EXPLICIT `authenticated` GRANT. `authenticated`
--      reaches all 21 of them ONLY through PUBLIC. A bare `revoke … from public`
--      therefore takes down every RLS policy that calls one of these helpers — reads
--      and writes alike, across admin AND mfin. The revoke and the grant are ONE
--      atomic change per function, in one transaction, grant first.
--
-- THE anon COMPATIBILITY EXCEPTION  (read this before changing any anon line below)
--   ⚠️ POSTGRESQL CHECKS FUNCTION EXECUTE PRIVILEGES DURING RLS POLICY EVALUATION, and it
--      offers no way to say "executable only when called from a policy". So if an
--      anon-accessible relation has an RLS expression that calls a helper, anon MUST hold
--      EXECUTE on that helper or every anonymous statement against that relation fails.
--
--      Live evidence settles the set at THREE functions, not thirteen. An earlier
--      reading matched at RELATION level — "anon holds some privilege on a table whose
--      policy calls this helper" — and produced thirteen. That over-approximates twice
--      over: it ignores the policy's `roles` (a policy addressed TO authenticated is
--      never evaluated for anon) and it ignores WHICH command privilege anon holds (a
--      DELETE policy is irrelevant if anon has only SELECT). The exact test is all three
--      conditions together:
--
--          a live policy calls the helper
--        AND that policy applies to anon
--        AND anon holds the privilege for that policy's command
--
--      Measured live, that leaves:
--        fn_can_access_organization(bigint)              3 deps  (organization_select,
--                                                        organization_application_select,
--                                                        organization_role_select)
--        fn_can_view_role(bigint)                        1 dep   (role_select)
--        fn_can_view_role_interface_privilege(bigint)    1 dep   (role_interface_privilege_select)
--
--      Every one of the other eighteen has anon_reachable_deps = 0 and loses anon EXECUTE.
--      ⚠️ NEVER WIDEN THIS BACK OUT on the grounds that a policy is TO public, or that
--         anon holds some privilege on the table. Both are true of functions in the
--         revoked eighteen, and neither is sufficient.
--
--   ⚠️ THE PRICE OF THE EXCEPTION, STATED PLAINLY: a helper that keeps anon EXECUTE stays
--      DIRECTLY INVOKABLE BY anon over PostgREST. It is not reachable "only through a
--      policy". That is acceptable for these three ONLY because each is a caller-derived
--      boolean READ-authorisation test, reached solely through SELECT policies: it
--      derives the subject from the caller, returns boolean, and discloses nothing beyond
--      caller-relative authorisation state. With no resolvable caller, auth.uid() is null
--      and all three answer false. No write path is involved — every anon-reachable
--      dependency is a SELECT policy.
--
--   ⚠️ THIS IS NOT THE SAME SHAPE AS fn_impersonation_scope OR
--      fn_effective_interface_privileges. Those take an ARBITRARY IDENTITY as an argument
--      and report that identity's privileges — an oracle. M-C and M-C1 closed them to
--      every client role and M-D keeps them closed (assertion 4.7). Never reason "the
--      other helpers kept anon, so this one may too": the test is whether the function can
--      answer a question about someone other than the caller.
--
--   ⚠️ THE EXCEPTION IS NOT TO BE ENGINEERED AWAY HERE. Do not revoke anon's table grants,
--      do not rewrite a policy, do not touch a D1-owned relation to make it disappear.
--      Those are separate, coordinated decisions.
--
-- ARCHITECTURE — DETERMINISTIC, NOT DISCOVERED
--   ⚠️ THE TARGET SET IS A LITERAL, REVIEWED MANIFEST (PART 1). Nothing at apply time
--      decides what to change. An earlier draft of this migration discovered targets
--      from pg_proc and recorded undo rows in a table it created; both are gone.
--      * NO object is created. This migration is ACL-only: no table, no restore point,
--        no persistent record of what it changed, in any schema. The paired probe
--        asserts that absence on every run.
--      * pg_policies is read in PREFLIGHT and in CLOSING ASSERTIONS only. It never
--        chooses a grant or a revoke.
--      * Preflight REFUSES — it does not adapt — on any drift from the reviewed state,
--        including a PUBLIC-executable admin function that is not in the manifest.
--        M-D never silently normalises an unknown function; it stops and names it.
--
--   Every manifest row declares a TARGET STATE per role. PUBLIC is revoked on all of them.
--   The other three roles are driven from two reviewed columns:
--
--     keep_auth = true           → GRANT authenticated   (RLS_HELPER, AUTHENTICATED_RPC)
--     keep_auth = false          → REVOKE authenticated  (TRIGGER_ONLY)
--     post_anon_required = true  → GRANT anon            (3 of 21; see above)
--     post_anon_required = false → REVOKE anon           (18 of 21)
--     service_role               → untouched, and proved untouched
--
--   ⚠️ post_anon_required IS ITS OWN REVIEWED COLUMN AND IS NOT DERIVABLE FROM
--      classification. Ten of the thirteen RLS_HELPERs have post_anon_required = false:
--      they are named only by policies anon never evaluates, or by policies on commands
--      anon cannot issue. Any rule of the form "RLS_HELPER ⇒ keep anon" grants anon
--      EXECUTE on ten functions that do not need it.
--
--   ⚠️ A TRIGGER FIRES WITHOUT THE SESSION ROLE HOLDING EXECUTE — verified experimentally
--      on PostgreSQL 17, not assumed. With a trigger function's ACL reduced to
--      {postgres, service_role} and has_function_privilege('authenticated', …) = false,
--      an UPDATE issued as `authenticated` still ran it. A client grant on a trigger
--      function buys nothing and only makes it an RPC surface.
--
--   ⚠️ NESTED CALLS ARE CHECKED AGAINST THE DEFINER, NOT THE SESSION ROLE. Several
--      manifest helpers are called from inside other SECURITY DEFINER functions owned by
--      postgres. Those call sites keep working after the revoke; only direct client
--      invocation and policy evaluation need a grant.
--
-- WHAT IS DELIBERATELY OUT OF SCOPE
--   ⚠️ service_role IS NOT TOUCHED. Every manifest function carries
--      `service_role=X/postgres` inherited from the schema default. Narrowing that
--      reaches D1-owned objects and needs coordination; the closing assertions PROVE
--      service_role's effective privileges are unchanged rather than leaving it to trust.
--   No function body, owner, volatility or SECURITY DEFINER/INVOKER flag changes.
--   No RLS policy, table, schema or ALTER DEFAULT PRIVILEGES change.
--   No M-A / M-B / M-C / M-C1 object changes beyond asserting their boundaries held.
--
-- ROLLBACK  supabase/rollbacks/20260927200500_admin_function_acl_normalization_rollback.sql
--
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — Baseline. Read before anything is touched.
-- ═══════════════════════════════════════════════════════════════════════════════

-- ⚠️ THE CLIENT ROLES MUST EXIST BEFORE has_function_privilege IS CALLED WITH THEM.
--    Without this guard a missing role raises a bare "role does not exist" from deep
--    inside a preflight query, which reads like a bug in this migration rather than a
--    statement about the database it is being applied to.
do $roles$
declare v_missing text;
begin
  select string_agg(r, ', ') into v_missing
  from unnest(array['anon','authenticated','service_role']) r
  where not exists (select 1 from pg_roles where rolname = r);
  if v_missing is not null then
    raise exception 'PREFLIGHT P0 FAILED: these client roles do not exist: %. This migration reasons about their EXECUTE privileges and will not guess. Nothing was changed.', v_missing;
  end if;
end $roles$;

create temporary table _md_live on commit drop as
select p.oid                                             as fn_oid,
       p.oid::regprocedure::text                         as signature,
       p.proname                                         as proname,
       p.proowner::regrole::text                         as owner,
       p.prosecdef                                       as secdef,
       (p.prorettype = 'pg_catalog.trigger'::regtype)    as is_trigger,
       left(md5(pg_get_functiondef(p.oid)), 12)          as def_hash,
       coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as raw_acl,
       has_function_privilege('public',        p.oid, 'EXECUTE') as pub_x,
       has_function_privilege('anon',          p.oid, 'EXECUTE') as anon_x,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_x,
       has_function_privilege('service_role',  p.oid, 'EXECUTE') as svc_x,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'authenticated'::regrole
                  and a.privilege_type = 'EXECUTE')      as auth_expl,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'anon'::regrole
                  and a.privilege_type = 'EXECUTE')      as anon_expl,
       exists (select 1 from aclexplode(p.proacl) a
                where a.grantee = 'service_role'::regrole
                  and a.privilege_type = 'EXECUTE')      as svc_expl
from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'admin' and p.prokind = 'f';

-- ⚠️ THE SURFACE THAT MUST NOT MOVE. Captured now, compared in PART 4. An ACL-only
--    migration that alters a policy, a table grant or a default privilege has done
--    something it did not advertise, and the closing assertions must be able to say so.
create temporary table _md_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                            as policy_hash,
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
  (select count(*) from _md_live)                                   as fn_count;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — THE REVIEWED MANIFEST.
--
-- ⚠️ THIS IS THE ONLY THING THAT DECIDES WHAT CHANGES. Every column except
--    `classification` and `keep_auth` is an OBSERVATION of the live database at review
--    time, and preflight refuses if any of them no longer holds. `classification` and
--    `keep_auth` are the two REVIEWED JUDGEMENTS, and they are here in plain sight
--    rather than derived by a rule at apply time.
--
--    pre_raw_acl is DOCUMENTATION, not an assertion. Once an ACL is materialised it
--    never returns to NULL and re-granted entries are APPENDED rather than restored to
--    their old position, so the raw array legitimately differs after a
--    forward→rollback→forward cycle while carrying identical privileges. Preflight
--    asserts on EFFECTIVE privileges and on explicit-grant presence, never on this text.
-- ═══════════════════════════════════════════════════════════════════════════════

create temporary table _md_manifest (
  signature           text    not null,
  classification      text    not null,
  keep_auth           boolean not null,  -- REVIEWED JUDGEMENT
  post_anon_required  boolean not null,  -- REVIEWED JUDGEMENT, from live evidence
  pre_anon_deps       integer not null,  -- anon-reachable policy deps at review time
  pre_pub_x           boolean not null,
  pre_anon            boolean not null,
  pre_auth_x          boolean not null,
  pre_auth_expl       boolean not null,
  pre_anon_expl       boolean not null,
  pre_svc_x           boolean not null,
  pre_svc_expl        boolean not null,
  pre_secdef          boolean not null,
  pre_trigger         boolean not null,
  pre_def_hash        text    not null,
  pre_policy_refs     integer not null,
  pre_raw_acl         text    not null
) on commit drop;

insert into _md_manifest
  (signature, classification, keep_auth, post_anon_required, pre_anon_deps,
   pre_pub_x, pre_anon, pre_auth_x, pre_auth_expl, pre_anon_expl,
   pre_svc_x, pre_svc_expl, pre_secdef, pre_trigger,
   pre_def_hash, pre_policy_refs, pre_raw_acl)
values
  -- RLS_HELPER --------------------------------------------------------------
  ('admin.fn_caller_organization_id()',                                           'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  false, false, '7741fbe5f034', 6,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_access_organization(bigint)',                                    'RLS_HELPER',        true,  true,  3,  true,  true,  true,  false, false, true,  true,  true,  false, 'ae6d62d2e135', 9,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_create_organization(bigint)',                                    'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '6f86c7c7ac4a', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_create_role(bigint,bigint)',                                     'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '6d144449824b', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_delete_organization(bigint)',                                    'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, 'f62c376d2eaa', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_manage_role(bigint,text)',                                       'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '406bc4825fa5', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_manage_role_interface_privilege(bigint,text)',                   'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '55398c5f6b1e', 3,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_manage_user_organization(bigint,text)',                          'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '32925197bfea', 6,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_update_organization(bigint,bigint)',                             'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '51edacd09550', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_view_role(bigint)',                                              'RLS_HELPER',        true,  true,  1,  true,  true,  true,  false, false, true,  true,  true,  false, 'fe4e1d0d2499', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_can_view_role_interface_privilege(bigint)',                          'RLS_HELPER',        true,  true,  1,  true,  true,  true,  false, false, true,  true,  true,  false, '8d54d469fed3', 1,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_is_valid_role_interface(bigint,bigint)',                             'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, '8adf2be84550', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_is_valid_user_organization(bigint,bigint)',                          'RLS_HELPER',        true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, 'eed16dd07dea', 2,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  -- AUTHENTICATED_RPC -------------------------------------------------------
  ('admin.fn_create_role_and_assign(bigint,bigint,text,text,text,jsonb,bigint[])', 'AUTHENTICATED_RPC', true,  false, 0,  true,  true,  true,  false, false, true,  true,  true,  false, 'ce418941b22b', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  -- TRIGGER_ONLY ------------------------------------------------------------
  ('admin.fn_cleanup_membership_access()',                                        'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  'c591dcf7035b', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_protect_organization_hierarchy()',                                   'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  'ac78cf7b754a', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_protect_role_scope()',                                               'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '7bf9e607fc26', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_protect_user_organization()',                                        'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '83ac22b32bf7', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_validate_primary_organization_consistency()',                        'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '9c43342ecdc5', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_validate_role_interface_privilege()',                                'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '7c5e1319447a', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres'),
  ('admin.fn_validate_user_role_assignment()',                                    'TRIGGER_ONLY',      false, false, 0,  true,  true,  true,  false, false, true,  true,  true,  true,  '9cb7dd338100', 0,   '=X/postgres postgres=X/postgres service_role=X/postgres')
;

alter table _md_manifest add column proname text;
update _md_manifest set proname = split_part(split_part(signature, '(', 1), '.', 2);

-- Policy references, re-derived live and compared against the manifest in preflight.
-- ⚠️ WORD BOUNDARIES, NOT SUBSTRING MATCHING. `fn_can_manage_role` is a prefix of
--    `fn_can_manage_role_interface_privilege`; `_` is a word character, so \m…\M
--    separates them. Naive substring counting conflates the two and would inflate every
--    count on the shorter name. All schemas are scanned, not just admin: mfin policies
--    call admin helpers.
--
-- ⚠️ anon_reachable IS PER COMMAND AND PER ROLE, NOT "anon TOUCHES THIS TABLE SOMEHOW".
--    A DELETE policy on a relation where anon holds only SELECT is never evaluated for
--    anon, and neither is a policy addressed `TO authenticated`. Matching on the relation
--    alone over-approximates, and over-approximating here means handing anon EXECUTE it
--    does not need — the wrong direction to be sloppy in.
create temporary table _md_polref on commit drop as
select distinct
  m.proname, pol.schemaname, pol.tablename, pol.policyname, pol.cmd, pol.roles,
  (
    -- does the policy apply to anon at all?
    exists (select 1 from unnest(pol.roles) rn
             where case when rn = 'public' then true
                        else pg_has_role('anon', rn, 'USAGE') end)
    and
    -- does anon hold the privilege for the command this policy guards?
    has_table_privilege('anon',
      (quote_ident(pol.schemaname) || '.' || quote_ident(pol.tablename))::regclass,
      case pol.cmd when 'SELECT' then 'SELECT'
                   when 'INSERT' then 'INSERT'
                   when 'UPDATE' then 'UPDATE'
                   when 'DELETE' then 'DELETE'
                   else 'SELECT, INSERT, UPDATE, DELETE' end)
  ) as anon_reachable
from _md_manifest m
join pg_policies pol
  on coalesce(pol.qual,'') || ' ' || coalesce(pol.with_check,'') ~ ('\m' || m.proname || '\M');

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — PREFLIGHT. Nine refusal conditions. Refuse, never adapt.
-- ═══════════════════════════════════════════════════════════════════════════════
do $preflight$
declare
  v_bad text;
  v_n   int;
begin
  ------------------------------------------------------------------- P1  present
  select string_agg(m.signature, ', ' order by m.signature) into v_bad
  from _md_manifest m
  where to_regprocedure(m.signature) is null;
  if v_bad is not null then
    raise exception 'PREFLIGHT P1 FAILED: these reviewed signatures do not exist: %. The manifest is stale — re-capture and re-review. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P2  no overloads
  -- ⚠️ AN OVERLOAD MAKES A BARE NAME AMBIGUOUS EVERYWHERE — in the policy scan, in the
  --    unlisted-PUBLIC check, and in a reviewer's head. Every manifest name was unique
  --    at review time and must stay unique, or the review no longer describes reality.
  select string_agg(q.x, '; ') into v_bad from (
    select m.signature || ' (' || o.c || ' functions share the name ' || m.proname || ')' as x
    from _md_manifest m
    cross join lateral (select count(*) as c from pg_proc p
                        join pg_namespace n on n.oid = p.pronamespace
                        where n.nspname = 'admin' and p.proname = m.proname) o
    where o.c <> 1
    order by m.signature) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P2 FAILED: overload ambiguity has appeared since review: %. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P3  owner
  select string_agg(l.signature || ' owned by ' || l.owner, ', ' order by l.signature) into v_bad
  from _md_manifest m join _md_live l on l.signature = m.signature
  where l.owner <> 'postgres';
  if v_bad is not null then
    raise exception 'PREFLIGHT P3 FAILED: these functions are no longer owned by postgres: %. Ownership decides SECURITY DEFINER identity; this migration will not re-ACL a function whose definer changed. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P4  starting ACL
  -- ⚠️ EFFECTIVE PRIVILEGES AND EXPLICIT-GRANT PRESENCE, NOT RAW proacl TEXT. Comparing
  --    the raw array would make this migration un-re-appliable after a rollback, because
  --    a restored ACL is textually reordered while being privilege-identical.
  select string_agg(q.x, '; ') into v_bad from (
    select l.signature || ' [pub ' || l.pub_x::text || '≠' || m.pre_pub_x::text
           || ', anon ' || l.anon_x::text || '≠' || m.pre_anon::text
           || ', auth ' || l.auth_x::text || '≠' || m.pre_auth_x::text
           || ', auth_explicit ' || l.auth_expl::text || '≠' || m.pre_auth_expl::text
           || ', anon_explicit ' || l.anon_expl::text || '≠' || m.pre_anon_expl::text
           || ', service_role ' || l.svc_x::text || '≠' || m.pre_svc_x::text
           || ', service_role_explicit ' || l.svc_expl::text || '≠' || m.pre_svc_expl::text
           || '] now: ' || l.raw_acl as x
    from _md_manifest m join _md_live l on l.signature = m.signature
    where l.pub_x     is distinct from m.pre_pub_x
       or l.anon_x    is distinct from m.pre_anon
       or l.auth_x    is distinct from m.pre_auth_x
       or l.auth_expl is distinct from m.pre_auth_expl
       or l.anon_expl is distinct from m.pre_anon_expl
       or l.svc_x     is distinct from m.pre_svc_x
       or l.svc_expl  is distinct from m.pre_svc_expl
    order by l.signature) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P4 FAILED: the starting ACL differs from the reviewed state: %. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P5  definition
  select string_agg(l.signature || ' (' || l.def_hash || ' ≠ reviewed ' || m.pre_def_hash || ')',
                    '; ' order by l.signature) into v_bad
  from _md_manifest m join _md_live l on l.signature = m.signature
  where l.def_hash <> m.pre_def_hash;
  if v_bad is not null then
    raise exception 'PREFLIGHT P5 FAILED: these function bodies changed since review: %. Classification was made by reading those bodies, so it no longer holds. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P6  shape
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _md_manifest m join _md_live l on l.signature = m.signature
  where l.secdef is distinct from m.pre_secdef
     or l.is_trigger is distinct from m.pre_trigger;
  if v_bad is not null then
    raise exception 'PREFLIGHT P6 FAILED: SECURITY DEFINER flag or trigger-return shape changed on: %. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P7  policy set
  -- ⚠️ THE RLS_HELPER CLASSIFICATION IS A CLAIM ABOUT LIVE POLICIES. If a helper is no
  --    longer named by any policy it may not need the authenticated grant this manifest
  --    hands it; if the count moved, the reviewed set is not the live set. Either way the
  --    manifest is stale and re-review is the remedy, not adaptation.
  select string_agg(q.x, '; ') into v_bad from (
    select m.signature || ' (' || o.c || ' live policy references, reviewed '
           || m.pre_policy_refs || ')' as x
    from _md_manifest m
    cross join lateral (select count(*) as c from _md_polref r where r.proname = m.proname) o
    where o.c <> m.pre_policy_refs
    order by m.signature) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P7 FAILED: live policy references no longer match the reviewed manifest: %. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------- P8  nothing unlisted
  -- ⚠️ THE CONDITION THAT KEEPS THIS MIGRATION HONEST OVER TIME. A function created in
  --    admin after review carries PUBLIC EXECUTE exactly as these did. M-D must not
  --    quietly normalise it under a review that never saw it — it names it and stops.
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _md_live l
  where l.pub_x
    and not exists (select 1 from _md_manifest m where m.signature = l.signature);
  if v_bad is not null then
    raise exception 'PREFLIGHT P8 FAILED: these admin functions are PUBLIC-executable but are NOT in the reviewed manifest: %. They were created after this manifest was captured. Classify them, extend the manifest, and re-run — M-D will not normalise a function nobody reviewed. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------ P9A  anon needed
  -- ⚠️ THE REVIEWED anon REQUIREMENT MUST STILL BE TRUE. A row marked
  --    post_anon_required = true claims that at least one live policy, on a relation anon
  --    can actually reach with the command that policy guards, calls this function. If
  --    that dependency is gone, granting anon EXECUTE would be handing out a privilege
  --    nothing needs — so M-D refuses and names it rather than quietly granting it.
  -- ⚠️ EXACT COUNT, NOT "AT LEAST ONE". fn_can_access_organization is reviewed at three
  --    anon-reachable dependencies; if two of the three were dropped it would still have
  --    "at least one" and the stale manifest would sail through. The reviewed number is
  --    evidence and is compared as evidence.
  select string_agg(q.x, '; ') into v_bad from (
    select m.signature || ' (' || o.c || ' anon-reachable dep(s), reviewed '
           || m.pre_anon_deps || ')' as x
    from _md_manifest m
    cross join lateral (select count(*) as c from _md_polref r
                        where r.proname = m.proname and r.anon_reachable) o
    where m.post_anon_required and o.c <> m.pre_anon_deps
    order by m.signature) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P9A FAILED: the reviewed anon requirement no longer matches live: %. A dependency was added or removed since review — re-capture the anon policy/privilege evidence and re-review. Nothing was changed.', v_bad;
  end if;

  -- and the reviewed set must be exactly the size it was reviewed at
  select count(*) into v_n from _md_manifest where post_anon_required;
  if v_n <> 3 then
    raise exception 'PREFLIGHT P9A FAILED: the manifest declares % anon exception(s); this migration was reviewed with exactly 3. Nothing was changed.', v_n;
  end if;

  ------------------------------------------------------------------ P9B  anon not needed
  -- ⚠️ AND THE CONVERSE, WHICH IS THE ONE THAT PROTECTS ANONYMOUS ACCESS. A row marked
  --    post_anon_required = false is about to LOSE anon EXECUTE. If an anon-reachable
  --    policy has since started calling it, that revoke would break every anonymous
  --    statement against the relation. Named, with the relation, so the fix is obvious.
  select string_agg(q.x, '; ') into v_bad from (
    select distinct m.signature || ' ← ' || r.schemaname || '.' || r.tablename
           || '.' || r.policyname || ' (' || r.cmd || ')' as x
    from _md_manifest m
    join _md_polref r on r.proname = m.proname
    where not m.post_anon_required and r.anon_reachable
    order by 1) q;
  -- a row marked false must also have been reviewed at zero dependencies; a non-zero
  -- reviewed count there would be an internally inconsistent manifest.
  if exists (select 1 from _md_manifest where not post_anon_required and pre_anon_deps <> 0) then
    raise exception 'PREFLIGHT P9B FAILED: the manifest is internally inconsistent — a row with post_anon_required = false records a non-zero reviewed dependency count. Nothing was changed.';
  end if;
  if v_bad is not null then
    raise exception 'PREFLIGHT P9B FAILED: these functions are reviewed as NOT needing anon EXECUTE, but an anon-reachable policy now calls them: %. Revoking anon would break anonymous access to those relations. Re-review before applying. Nothing was changed.', v_bad;
  end if;

  ------------------------------------------------------------------ P10  service_role
  -- ⚠️ REVOKING PUBLIC CAN SILENTLY TAKE service_role DOWN WITH IT. A function whose ACL
  --    has no `service_role=X` entry is reachable by service_role ONLY through PUBLIC —
  --    exactly as authenticated is — so the PUBLIC revoke removes BOTH. This migration
  --    declares service_role out of scope, so it must prove service_role's access does
  --    not depend on the grant it is about to remove. Measured on PostgreSQL 17: with a
  --    fixture function at `=X/postgres postgres=X/postgres`, revoking PUBLIC flipped
  --    has_function_privilege('service_role', …) from true to false.
  --
  --    On live every reviewed function carries `service_role=X/postgres` from schema
  --    admin's default privileges (20260926100000:150-152), so this passes — but it is
  --    asserted, not assumed, because the default could change and the failure is silent.
  select string_agg(l.signature || ' (' || l.raw_acl || ')', '; ' order by l.signature) into v_bad
  from _md_manifest m join _md_live l on l.signature = m.signature
  where l.svc_x and not l.svc_expl;
  if v_bad is not null then
    raise exception 'PREFLIGHT P10 FAILED: service_role reaches these functions only through PUBLIC, so revoking PUBLIC would silently remove its EXECUTE: %. service_role is out of scope for M-D; grant it explicitly first, or re-review. Nothing was changed.', v_bad;
  end if;

  select count(*) into v_n from _md_manifest;
  raise notice 'Preflight passed: % reviewed function(s), % keeping an explicit authenticated grant.',
               v_n, (select count(*) from _md_manifest where keep_auth);
end $preflight$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 3 — Apply. Manifest-driven, one transaction.
--
-- ⚠️ GRANT BEFORE REVOKE. Within a transaction the ordering is invisible to other
--    sessions, but it keeps the reasoning honest: at no point in this script is a policy
--    helper reachable by neither PUBLIC nor authenticated. The ordering is free; the
--    alternative is a window nobody should have to think about.
--
-- ⚠️ `revoke … from anon` IS A PROVEN NO-OP HERE, AND IS ISSUED ANYWAY. Preflight P4
--    asserts pre_anon_expl = false for every row, so anon holds no explicit grant and
--    loses its access by way of the PUBLIC revoke. The explicit statement costs nothing
--    and makes the intent survive a future grant nobody remembers making.
-- ═══════════════════════════════════════════════════════════════════════════════
do $apply$
declare r record; v_g int := 0; v_r int := 0; v_a int := 0;
begin
  for r in select signature, keep_auth, post_anon_required, classification
           from _md_manifest
           order by classification, signature
  loop
    -- authenticated is driven TO the declared target, not merely granted. A TRIGGER_ONLY
    -- function that already carries an explicit authenticated grant must LOSE it: the
    -- classification says no client role executes it, and leaving a stale grant behind
    -- would make the closing assertion a lie.
    if r.keep_auth then
      execute format('grant execute on function %s to authenticated', r.signature);
      v_g := v_g + 1;
    else
      execute format('revoke execute on function %s from authenticated', r.signature);
    end if;
    -- anon is driven to the reviewed target too. A grant here is the compatibility
    -- exception documented in the header, not an oversight; P9A proved it is still needed
    -- and P9B proved every revoked row is safe to revoke.
    if r.post_anon_required then
      execute format('grant execute on function %s to anon', r.signature);
      v_a := v_a + 1;
    else
      execute format('revoke execute on function %s from anon', r.signature);
    end if;

    execute format('revoke execute on function %s from public', r.signature);
    v_r := v_r + 1;
  end loop;
  raise notice 'Applied: % function(s) closed to PUBLIC; % explicit authenticated grant(s); % explicit anon grant(s) for RLS compatibility.', v_r, v_g, v_a;
end $apply$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 4 — Closing assertions. Prove the intended change and only the intended change.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_pre  record;
  v_bad  text;
  v_n    int;
begin
  create temporary table _md_post on commit drop as
  select p.oid::regprocedure::text                         as signature,
         p.proowner::regrole::text                         as owner,
         p.prosecdef                                       as secdef,
         left(md5(pg_get_functiondef(p.oid)), 12)          as def_hash,
         coalesce(array_to_string(p.proacl, ' '), '(NULL = PUBLIC EXECUTE)') as raw_acl,
         has_function_privilege('public',        p.oid, 'EXECUTE') as pub_x,
         has_function_privilege('anon',          p.oid, 'EXECUTE') as anon_x,
         has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_x,
         has_function_privilege('service_role',  p.oid, 'EXECUTE') as svc_x,
         exists (select 1 from aclexplode(p.proacl) a
                  where a.grantee = 'authenticated'::regrole
                    and a.privilege_type = 'EXECUTE')      as auth_expl,
         exists (select 1 from aclexplode(p.proacl) a
                  where a.grantee = 'anon'::regrole
                    and a.privilege_type = 'EXECUTE')      as anon_expl
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f';

  -- 4.1 every manifest row reached its intended posture -----------------------
  select string_agg(q.x, '; ') into v_bad from (
    select o.signature || ' [pub=' || o.pub_x::text || ' anon=' || o.anon_x::text
           || ' anon_explicit=' || o.anon_expl::text
           || ' auth=' || o.auth_x::text || ' auth_explicit=' || o.auth_expl::text
           || ' service_role=' || o.svc_x::text || '] ' || o.raw_acl as x
    from _md_manifest m join _md_post o on o.signature = m.signature
    where o.pub_x
       or o.anon_x     is distinct from m.post_anon_required
       or o.anon_expl  is distinct from m.post_anon_required
       or o.auth_x     is distinct from m.keep_auth
       or o.auth_expl  is distinct from m.keep_auth
       or o.svc_x      is distinct from m.pre_svc_x
    order by o.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: these functions did not reach the intended posture: %', v_bad;
  end if;

  -- 4.2 nothing in admin is PUBLIC-executable any more ------------------------
  -- ⚠️ RESTATED OVER THE WHOLE SCHEMA rather than over the manifest. P8 proved the
  --    manifest covered every PUBLIC holder; this proves the apply loop closed all of them.
  select string_agg(o.signature, ', ' order by o.signature) into v_bad
  from _md_post o where o.pub_x;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: still PUBLIC-executable in admin: %', v_bad;
  end if;

  -- 4.2b anon executes nothing beyond the reviewed exception set ---------------
  -- ⚠️ THE anon EXCEPTION MUST STAY AN EXCEPTION. Schema-wide, not manifest-wide: a
  --    function outside the manifest that anon can execute is either a new function
  --    nobody reviewed or evidence this loop overreached. Either way it is named here.
  select string_agg(q.x, ', ') into v_bad from (
    select o.signature as x
    from _md_post o
    where o.anon_x
      and not exists (select 1 from _md_manifest m
                       where m.signature = o.signature and m.post_anon_required)
    order by o.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: anon can execute admin functions outside the reviewed anon-required set: %', v_bad;
  end if;

  -- 4.3 every live policy helper is still executable by authenticated ---------
  -- ⚠️ THE FAILURE MODE THIS WHOLE MIGRATION IS SHAPED AROUND. Re-derived from
  --    pg_policies across ALL schemas, not read back from the manifest — a manifest bug
  --    must not be able to certify itself.
  select string_agg(q.x, ', ') into v_bad from (
    select distinct o.signature as x
    from _md_post o
    join pg_proc p on p.oid::regprocedure::text = o.signature
    where exists (select 1 from pg_policies pol
                   where coalesce(pol.qual,'') || ' ' || coalesce(pol.with_check,'')
                         ~ ('\m' || p.proname || '\M'))
      and not o.auth_x) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: functions named by a live policy that authenticated can no longer execute: %', v_bad;
  end if;

  -- 4.4 no body, owner or security flag moved ---------------------------------
  select count(*) into v_n from _md_post;
  if v_n <> (select fn_count from _md_surface) then
    raise exception 'POST-CONDITION FAILED: the number of functions in admin changed during this migration (% → %).',
                    (select fn_count from _md_surface), v_n;
  end if;
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _md_live l join _md_post o on o.signature = l.signature
  where o.def_hash <> l.def_hash
     or o.owner    <> l.owner
     or o.secdef   is distinct from l.secdef;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: body, owner or SECURITY DEFINER flag changed on: %', v_bad;
  end if;

  -- 4.5 no function OUTSIDE the manifest had its ACL touched ------------------
  -- ⚠️ THE PROOF THAT THE MANIFEST WAS ACTUALLY THE WHOLE TARGET SET. Without it, an
  --    apply loop that quietly widened its scope would pass every check above.
  select string_agg(q.x, '; ') into v_bad from (
    select l.signature || ' (' || l.raw_acl || ' → ' || o.raw_acl || ')' as x
    from _md_live l join _md_post o on o.signature = l.signature
    where not exists (select 1 from _md_manifest m where m.signature = l.signature)
      and (l.raw_acl <> o.raw_acl)
    order by l.signature) q;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: the ACL of a function outside the manifest changed: %', v_bad;
  end if;

  -- 4.6 policies, default privileges and table grants are untouched -----------
  select * into v_pre from _md_surface;
  if (select md5(coalesce(string_agg(
               p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
               array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
               E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy changed. This migration is ACL-only.';
  end if;
  if (select md5(coalesce(string_agg(
               d.defaclrole::regrole::text||'|'||d.defaclobjtype::text||'|'||d.defaclacl::text,
               E'\n' order by d.defaclrole::regrole::text, d.defaclobjtype::text), ''))
        from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace
       where n.nspname = 'admin') <> v_pre.default_acl_hash then
    raise exception 'POST-CONDITION FAILED: ALTER DEFAULT PRIVILEGES changed. This migration must not touch them.';
  end if;
  if (select md5(coalesce(string_agg(
               n.nspname||'.'||c.relname||'|'||coalesce(c.relacl::text,''),
               E'\n' order by n.nspname, c.relname), ''))
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'admin' and c.relkind in ('r','v','m','p','f')) <> v_pre.table_acl_hash then
    raise exception 'POST-CONDITION FAILED: a table or view grant in admin changed. This migration is function-ACL-only.';
  end if;

  -- 4.7 the earlier D2 boundaries still hold ----------------------------------
  -- ⚠️ M-A, M-C AND M-C1 CLOSED DIFFERENT DOORS. A grant loop that overreached could
  --    reopen one of them while satisfying every check above, so they are named.
  if has_function_privilege('authenticated','admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('anon',        'admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('service_role','admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('anon',        'admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('service_role','admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('anon',        'admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE') then
    raise exception 'POST-CONDITION FAILED: an M-A / M-C / M-C1 boundary was reopened by this migration.';
  end if;
  if not has_function_privilege('authenticated','admin.fn_authorized_organizations()','EXECUTE') then
    raise exception 'POST-CONDITION FAILED: M-B fn_authorized_organizations is no longer executable by authenticated.';
  end if;

  raise notice 'M-D applied. PUBLIC holds EXECUTE on no function in admin. % helper(s) carry an explicit authenticated grant. % helper(s) retain an explicit anon grant, which is the documented RLS compatibility exception and leaves them directly invokable by anon — see the header. service_role unchanged.',
               (select count(*) from _md_manifest where keep_auth),
               (select count(*) from _md_manifest where post_anon_required);
end $post$;

commit;

-- PostgREST caches the schema; without this the new ACLs are not reflected until it
-- reloads on its own.
notify pgrst, 'reload schema';

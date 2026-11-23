-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260927200600  —  provider authority rewire  (M-E)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHAT THIS CHANGES
--   EIGHT EXECUTABLE authority comparisons against the EDITABLE BUSINESS CODE
--       organization_code = 'DRUTHION_PLATFORM'
--   become comparisons against the TRUSTED PROVIDER MARKER introduced by M-A
--       organization_id   = admin.fn_provider_organization_id()
--   across exactly SIX routines. Nothing else changes anywhere.
--
--   ⚠️ EIGHT PREDICATES, NOT THIRTEEN TEXT OCCURRENCES. Live carries 13 textual mentions
--      of DRUTHION_PLATFORM across admin function bodies; only eight are executable
--      authority predicates. The rest are comments and error messages:
--        fn_assign_access                  3 textual → 1 predicate (2 comment/error)
--        fn_is_valid_user_role_assignment  3 textual → 1 predicate (2 comment/doc)
--        fn_sync_role_holders              1 textual → 0 predicates — NOT TOUCHED
--      A raw text counter is not a security invariant: it refuses correct work, and it
--      can be satisfied by editing a comment. PART 1 measures predicate SHAPE on
--      comment-stripped source and reports raw text only as provenance. Prose that
--      mentions the code is deliberately left alone — after M-E, five textual mentions
--      remain and zero executable predicates do.
--
--   ⚠️ TWO OF THE SIX ARE CROSS-OWNER. fn_assign_access and
--      fn_is_valid_user_role_assignment belong to the user-role / access workflows, not
--      to the platform foundation. M-E touches them ONLY because each independently
--      re-implements the provider-identity invariant that the foundation owns. This is a
--      mechanical provider-identity rewire of one predicate in each: no workflow, no
--      exception behaviour, no membership, provisioning, privilege, ROOT-application or
--      ROOT-interface semantics change. fn_is_valid_user_role_assignment is live RLS
--      enforcement and M-D records its posture as
--      postgres=X service_role=X authenticated=X — preserved and asserted.
--
--   ⚠️ THIS IS AN IDENTITY-SOURCE REWIRE, NOT A PERMISSIONS CHANGE. Before M-E, anyone
--      who could edit an organization's code through the Organization Hub form could move
--      platform authority to another organization, or revoke it from every administrator
--      at once by renaming one row. After M-E the code is decoration: authority follows
--      the marker, which no application surface can write.
--
-- THE ONE RULE APPLIED, SIX TIMES
--       <alias>.organization_code = 'DRUTHION_PLATFORM'
--    →  <alias>.organization_id   = admin.fn_provider_organization_id()
--   and NOTHING else in any predicate. Every independent conjunct survives verbatim:
--   parent_organization_id IS NULL, status = true, role status, user_role status,
--   membership, privilege filters, the ROOT-interface withholding arm, hierarchy shape.
--
--   ⚠️ PROVIDER IDENTITY AND PROVIDER OPERATIONAL VALIDITY ARE DIFFERENT THINGS, and the
--      resolver only answers the first. admin.fn_provider_organization_id() is literally
--          select pp.organization_id from admin.platform_provider pp;
--      It does NOT check status, and it does NOT check root-ness. Every caller that
--      required an ACTIVE ROOT before still requires an active root, written out in the
--      caller exactly as it was. Replacing "identity + active + root" with bare "identity"
--      would silently widen authority to a deactivated or reparented provider.
--
--   ⚠️ FAILING CLOSED IS PRESERVED. With no marker row the resolver returns NULL,
--      `o.organization_id = NULL` evaluates to NULL, and every predicate is false —
--      exactly what happens today when no organization carries the code.
--
-- THE TWO PLACES THIS COULD GO WRONG, AND WHAT STOPS THEM
--   ⚠️ OCCURRENCE 6 — fn_platform_root_organization_picker's child arm — reads
--          o.parent_organization_id = (select r.organization_id from admin.organization r
--                                       where r.organization_code = 'DRUTHION_PLATFORM'
--                                         and r.parent_organization_id is null)
--      and has NO `r.status = true`. Simplifying it to a bare
--      `o.parent_organization_id = admin.fn_provider_organization_id()` would DROP the root
--      requirement: today a reparented provider makes that subquery return no row and the
--      children disappear; the bare form would keep showing them. So the subquery is kept
--      and only its identity half is swapped. `r.status = true` is deliberately NOT added:
--      root-required / active-not-required is today's behaviour for this arm alone, and
--      M-E does not fix semantic inconsistencies. PART 3 asserts BOTH halves of that —
--      root still present, status still absent.
--
--   ⚠️ OCCURRENCES 3 AND 4 are the positive and the negative half of ONE decision inside
--      fn_effective_interface_privileges: arm 3 grants the Platform Root expansion, the
--      closing WHERE withholds it outside active ROOT interfaces. If the two ever used
--      different provider criteria the function would grant on one definition and withhold
--      on another, and a probe that merely counted occurrences would report success.
--      PART 3 extracts both predicates and requires them to be textually identical.
--
-- HOW THE BODIES GOT HERE
--   ⚠️ NOT RETYPED. The four replacement bodies are pg_get_functiondef output whose
--      pre-change hashes were verified byte-identical to the live catalog, with one
--      mechanical substitution applied. Preflight refuses unless the live hashes are still
--      75966e155271 / 3645b247e490 / f3fceaf3ee9b / 85dea086c435 / ac22a082938a /
--      392d223053ff (normalised), and PART 3 requires the results to hash to
--      e891b78ef915 / 3d9e87eb9d59 / ebc857a00a67 / 74cc08280e5a / 2a2dc9342ca6 /
--      0ce0f45debde.
--      Those eight constants make this migration deterministic: it can only transform the
--      exact bodies it was reviewed against, into the exact bodies that were reviewed.
--
-- DEFINITION HASHES ARE LINE-ENDING-NORMALISED
--   ⚠️ EVERY DEFINITION COMPARISON IN THIS FILE NORMALISES CRLF AND BARE CR TO LF BEFORE
--      HASHING, and the rollback and the probes use the identical expression. Raw and
--      normalised hashes are never mixed.
--
--      The reason is the deployment path, not the SQL. These migrations are applied by
--      pasting them into the Supabase SQL Editor; a browser, clipboard or editor may
--      rewrite line endings in transit even when Git preserved the repository bytes. The
--      live body of fn_effective_interface_privileges happens to be stored with CRLF while
--      the other three are LF, so a raw hash would make a correct deployment refuse — or,
--      worse, make the rollback unable to reproduce its own baseline. An earlier draft of
--      M-E did exactly that and failed its own post-condition.
--
--      What is NOT given up: the normalised hash still changes on any substantive edit —
--      a renamed column, a dropped conjunct, a reordered arm, one changed character of
--      SQL. Only the end-of-line representation is ignored. The reviewed pre-hash of the
--      evaluator is therefore f3fceaf3ee9b (normalised) rather than d1b37d6dfd9d (raw
--      CRLF); they are the same body.
--
--      This file is plain LF throughout and is safe to commit, open, save and paste.
--
-- ACL SAFETY
--   ⚠️ CREATE OR REPLACE ONLY. NEVER DROP. Measured on PostgreSQL 17: CREATE OR REPLACE
--      preserves proacl byte-for-byte, while DROP ... CASCADE + CREATE restores
--      `=X/postgres` (PUBLIC EXECUTE) *and silently drops dependent RLS policies* — in the
--      measurement, organization_select went with it. A plain DROP would at least fail on
--      the dependency; DROP CASCADE would not. M-E contains no DROP, and PART 3 compares a
--      hash of every admin function ACL taken before the replacements.
--
-- OUT OF SCOPE, DELIBERATELY
--   fn_is_confirmed_administrator() and fn_can_access_organization(bigint) carry no
--   provider-code predicate — they inherit authority transitively and are NOT touched.
--   fn_sync_role_holders(bigint) mentions the code in ONE COMMENT and is NOT touched:
--   modifying a function to remove prose is a change without a reason.
--   The three frontend organization_code lookups are NOT touched, and
--   fn_provider_organization_id() is NOT granted to authenticated: the M-A boundary stays
--   shut. Frontend cleanup is a separate decision (M-F).
--   No table, no schema, no default privilege, no policy, no provider marker, no hierarchy.
--
-- ROLLBACK  supabase/rollbacks/20260927200600_provider_authority_rewire_rollback.sql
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
-- PART 1 — PREFLIGHT. Twelve conditions. Refuse and name the difference; never adapt.
-- ═══════════════════════════════════════════════════════════════════════════════
do $preflight$
declare
  v_bad text;
  v_n   int;
  v_id  bigint;
  v_code_id bigint;
begin
  -- P1 -------------------------------------------------------------- marker table
  if to_regclass('admin.platform_provider') is null then
    raise exception 'PREFLIGHT P1 FAILED: admin.platform_provider does not exist. M-A is not in effect on this database, so there is no trusted identity to rewire to. Nothing was changed.';
  end if;

  -- P2 ------------------------------------------------------------ exactly one row
  select count(*) into v_n from admin.platform_provider;
  if v_n <> 1 then
    raise exception 'PREFLIGHT P2 FAILED: admin.platform_provider holds % row(s); exactly one is required. Provider identity is ambiguous and this migration will not choose. Nothing was changed.', v_n;
  end if;

  -- P3 ---------------------------------------------------------------- resolver
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'PREFLIGHT P3 FAILED: admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;

  -- P4 ------------------------------------------------------------ resolver non-null
  select admin.fn_provider_organization_id() into v_id;
  if v_id is null then
    raise exception 'PREFLIGHT P4 FAILED: the provider resolver returned NULL. Rewiring authority onto it would fail every authority check closed, platform-wide. Nothing was changed.';
  end if;

  -- P5 --------------------------------------- resolver agrees with the current code
  -- ⚠️ THE LAST MOMENT THE TWO IDENTITY SOURCES CAN BE COMPARED. After this migration the
  --    code no longer decides anything, so a disagreement could never be detected again —
  --    and applying M-E on top of a disagreement would MOVE authority rather than preserve
  --    it, which is the one thing this migration must not do.
  select o.organization_id into v_code_id
  from admin.organization o
  where o.organization_code = 'DRUTHION_PLATFORM'
    and o.parent_organization_id is null
    and o.status = true;
  if v_code_id is null then
    raise exception 'PREFLIGHT P5 FAILED: no active root organization carries organization_code = DRUTHION_PLATFORM, so the pre-M-E behaviour cannot be reproduced or compared. Nothing was changed.';
  end if;
  if v_code_id <> v_id then
    raise exception 'PREFLIGHT P5 FAILED: identity disagreement — the marker designates organization_id %, the DRUTHION_PLATFORM active root is organization_id %. Applying M-E would MOVE authority from the second to the first rather than preserve it. Resolve the disagreement first. Nothing was changed.', v_id, v_code_id;
  end if;

  -- P6 ------------------------------------------------- provider is an active root
  if not exists (select 1 from admin.organization o
                  where o.organization_id = v_id
                    and o.parent_organization_id is null
                    and o.status = true) then
    raise exception 'PREFLIGHT P6 FAILED: the designated provider (organization_id %) is not an active root. Every rewritten predicate still requires an active root, so authority would be broken on apply. Nothing was changed.', v_id;
  end if;

  -- P7 ─────────────────────── EXACTLY EIGHT EXECUTABLE PROVIDER PREDICATES
  -- ⚠️ THIS CHECK USED TO COUNT RAW TEXT, AND THAT WAS A DESIGN ERROR. Live carries 13
  --    textual occurrences of DRUTHION_PLATFORM across admin function bodies, but only
  --    EIGHT of them are executable authority predicates; the rest are comments and error
  --    messages. A raw counter therefore refused a correct migration — and, worse, would
  --    have been satisfiable by editing a comment. Authority scope is now measured by
  --    predicate SHAPE on comment-stripped source, and raw text is reported separately as
  --    provenance only (P7c).
  select coalesce(sum(l.exec_predicates), 0) into v_n from _me_live l;
  if v_n <> 8 then
    raise exception 'PREFLIGHT P7a FAILED: % executable provider predicate(s) across admin function bodies; exactly 8 were reviewed. The authority surface changed since review. Nothing was changed.', v_n;
  end if;

  -- P7b ─────── in exactly the six reviewed routines, at the reviewed multiplicity
  select string_agg(q.x, '; ') into v_bad from (
    select l.signature || ' has ' || l.exec_predicates || ' executable predicate(s)' as x
    from _me_live l
    where l.exec_predicates > 0
      and not exists (select 1 from _me_targets t
                       where t.signature = l.signature and t.occurrences = l.exec_predicates)
    order by l.signature) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P7b FAILED: executable provider predicates appear outside the reviewed distribution: %. Reviewed: fn_user_holds_admin_role 1, fn_is_confirmed_administrator_in_org 1, fn_effective_interface_privileges 2, fn_platform_root_organization_picker 2, fn_assign_access 1, fn_is_valid_user_role_assignment 1. Nothing was changed.', v_bad;
  end if;
  select string_agg(t.signature || ' (' || l.exec_predicates || ' ≠ reviewed ' || t.occurrences || ')',
                    '; ' order by t.signature) into v_bad
  from _me_targets t join _me_live l on l.signature = t.signature
  where l.exec_predicates <> t.occurrences;
  if v_bad is not null then
    raise exception 'PREFLIGHT P7b FAILED: reviewed routines no longer carry the expected executable predicate counts: %. Nothing was changed.', v_bad;
  end if;

  -- P7c ─────────────── the expected predicate SHAPE is present in each routine
  -- ⚠️ COUNTING IS NOT RECOGNISING. A body could hold the right NUMBER of provider
  --    predicates in the wrong place. Each reviewed routine must contain the identity
  --    predicate next to the conjuncts the review depended on, so the mechanical
  --    substitution lands where it was reviewed to land.
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _me_targets t join _me_live l on l.signature = t.signature
  where not exists (
    select 1 from regexp_matches(
      regexp_replace(regexp_replace(
        (select p.prosrc from pg_proc p where p.oid = to_regprocedure(t.signature)),
        '/\*.*?\*/', ' ', 'gs'), '--[^' || chr(10) || ']*', ' ', 'g'),
      '\morganization_code\M\s*=\s*''DRUTHION_PLATFORM''\s*(and|AND)\s+[a-z]+\.parent_organization_id\s+(is|IS)\s+(null|NULL)', 'g'));
  if v_bad is not null then
    raise exception 'PREFLIGHT P7c FAILED: the reviewed predicate shape (identity immediately followed by the root conjunct) is not present in: %. The substitution was reviewed against that shape. Nothing was changed.', v_bad;
  end if;

  -- P7d ─────────────────────── raw text is PROVENANCE, reported and not judged
  raise notice 'P7 provenance: % raw DRUTHION_PLATFORM text occurrence(s) across admin function bodies, of which % are executable authority predicates. The remainder are comments and error messages and are deliberately left alone.',
               (select coalesce(sum(l.code_occurrences), 0) from _me_live l),
               (select coalesce(sum(l.exec_predicates), 0) from _me_live l);

  -- P9 ------------------------------------------------------------ definition hashes
  select string_agg(l.signature || ' (' || l.def_hash || ' ≠ reviewed ' || t.pre_hash || ')',
                    '; ' order by l.signature) into v_bad
  from _me_targets t join _me_live l on l.signature = t.signature
  where l.def_hash <> t.pre_hash;
  if v_bad is not null then
    raise exception 'PREFLIGHT P9 FAILED: these bodies are not the ones this migration was written against: %. The replacement bodies were derived from the reviewed text by a mechanical substitution; against a different body they would discard whatever changed. Nothing was changed.', v_bad;
  end if;
  select string_agg(t.signature, ', ' order by t.signature) into v_bad
  from _me_targets t where to_regprocedure(t.signature) is null;
  if v_bad is not null then
    raise exception 'PREFLIGHT P9 FAILED: these reviewed routines do not exist: %. Nothing was changed.', v_bad;
  end if;

  -- P10 ------------------------------------------------------------- audited ACLs
  -- ⚠️ CHECKED BEFORE THE REPLACE SO THE POST-CONDITION MEANS SOMETHING. "ACLs unchanged"
  --    is only reassuring if they were the audited ones to begin with.
  select string_agg(q.x, '; ') into v_bad from (
    select l.signature || ' [pub ' || l.pub_x::text || '≠' || t.pre_pub::text
           || ', anon ' || l.anon_x::text || '≠' || t.pre_anon::text
           || ', auth ' || l.auth_x::text || '≠' || t.pre_auth::text
           || ', service_role ' || l.svc_x::text || '≠' || t.pre_svc::text
           || '] now: ' || l.raw_acl as x
    from _me_targets t join _me_live l on l.signature = t.signature
    where l.pub_x      is distinct from t.pre_pub
       or l.anon_x     is distinct from t.pre_anon
       or l.auth_x     is distinct from t.pre_auth
       or l.svc_x      is distinct from t.pre_svc
       or l.auth_expl  is distinct from t.pre_auth_expl
       or l.anon_expl  is distinct from t.pre_anon_expl
       or l.svc_expl   is distinct from t.pre_svc_expl
    order by l.signature) q;
  if v_bad is not null then
    raise exception 'PREFLIGHT P10 FAILED: current ACLs differ from the audited state: %. Nothing was changed.', v_bad;
  end if;
  -- shape must survive too: this migration re-emits these attributes and must not alter them
  -- ⚠️ VOLATILITY IS PER FUNCTION, NOT A BLANKET RULE. Five of the six are STABLE;
  --    fn_assign_access is VOLATILE because it writes user_role rows. An earlier draft
  --    asserted STABLE for all six and refused on the one that was correctly volatile.
  select string_agg(l.signature || ' (' || l.volatility::text || ' ≠ reviewed ' || t.pre_volatility::text || ')',
                    '; ' order by l.signature) into v_bad
  from _me_targets t join _me_live l on l.signature = t.signature
  where l.owner <> 'postgres' or not l.secdef
     or l.volatility::text <> t.pre_volatility::text
     or l.config <> 'search_path=admin, pg_temp';
  if v_bad is not null then
    raise exception 'PREFLIGHT P10 FAILED: owner / SECURITY DEFINER / volatility / pinned search_path is not the audited shape on: %. Nothing was changed.', v_bad;
  end if;

  -- P11 ------------------------------------------------- policy surface is sane
  -- ⚠️ NO POLICY MENTIONS THE LITERAL, so none should need rewiring; if one has appeared,
  --    M-E would leave an authority path behind and claim zero. The baseline hash captured
  --    in PART 0 is what PART 3 compares against for "unchanged".
  select string_agg(p.schemaname||'.'||p.tablename||'.'||p.policyname, ', ') into v_bad
  from pg_policies p
  where coalesce(p.qual,'') || ' ' || coalesce(p.with_check,'') like '%DRUTHION_PLATFORM%';
  if v_bad is not null then
    raise exception 'PREFLIGHT P11 FAILED: RLS policies reference the provider code directly: %. M-E rewires functions only and would leave these behind. Nothing was changed.', v_bad;
  end if;

  -- P12 ------------------------------------- M-A / M-B / M-C / M-C1 / M-D boundaries
  if has_function_privilege('anon',         'admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_provider_organization_id()','EXECUTE')
     or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE') then
    raise exception 'PREFLIGHT P12 FAILED: the M-A resolver boundary is already open to a client role. Nothing was changed.';
  end if;
  if not has_function_privilege('authenticated','admin.fn_authorized_organizations()','EXECUTE')
     or has_function_privilege('anon',        'admin.fn_authorized_organizations()','EXECUTE')
     or has_function_privilege('service_role','admin.fn_authorized_organizations()','EXECUTE')
     or has_function_privilege('public',      'admin.fn_authorized_organizations()','EXECUTE') then
    raise exception 'PREFLIGHT P12 FAILED: the M-B boundary on fn_authorized_organizations is not authenticated-only. Nothing was changed.';
  end if;
  if has_function_privilege('public',       'admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('anon',        'admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('service_role','admin.fn_effective_interface_privileges(bigint,bigint)','EXECUTE')
     or has_function_privilege('public',       'admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('anon',         'admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('authenticated','admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_impersonation_scope(bigint,bigint,bigint)','EXECUTE') then
    raise exception 'PREFLIGHT P12 FAILED: an M-C / M-C1 evaluator boundary is open to a client role. Nothing was changed.';
  end if;
  select string_agg(l.signature, ', ' order by l.signature) into v_bad from _me_live l where l.pub_x;
  if v_bad is not null then
    raise exception 'PREFLIGHT P12 FAILED: M-D is not in effect — these admin functions are PUBLIC-executable: %. Nothing was changed.', v_bad;
  end if;
  select string_agg(l.signature, ', ' order by l.signature) into v_bad
  from _me_live l
  where l.anon_x
    and l.signature not in ('admin.fn_can_access_organization(bigint)',
                            'admin.fn_can_view_role(bigint)',
                            'admin.fn_can_view_role_interface_privilege(bigint)');
  if v_bad is not null then
    raise exception 'PREFLIGHT P12 FAILED: M-D anon posture changed — anon can execute outside the reviewed exception set: %. Nothing was changed.', v_bad;
  end if;

  raise notice 'Preflight passed: provider organization_id = %, % executable provider predicate(s) across % reviewed routine(s), all hashes and ACLs as audited.',
               v_id,
               (select coalesce(sum(l.exec_predicates), 0) from _me_live l),
               (select count(*) from _me_targets);
end $preflight$;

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
         AND o.organization_id = admin.fn_provider_organization_id()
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
        and o.organization_id = admin.fn_provider_organization_id()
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
          and o.organization_id = admin.fn_provider_organization_id()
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
          and o.organization_id = admin.fn_provider_organization_id()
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
      (o.organization_id = admin.fn_provider_organization_id() and o.parent_organization_id is null)
      or o.parent_organization_id = (
        select r.organization_id from admin.organization r
        where r.organization_id = admin.fn_provider_organization_id() and r.parent_organization_id is null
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
                      AND o.organization_id = admin.fn_provider_organization_id()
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
-- PART 3 — Post-conditions. Prove the intended change, and only the intended change.
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
declare
  v_pre  record;
  v_bad  text;
  v_n    int;
  v_d    int;
  v_src  text;
begin
  create temporary table _me_post on commit drop as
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
          ~ '\mfn_provider_organization_id\M')             as calls_resolver,
         p.prosrc                                          as src
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.prokind = 'f';

  -- 3.1 ── zero EXECUTABLE provider predicates left, anywhere in admin ---------
  -- ⚠️ EXECUTABLE, NOT TEXTUAL. Comments and error messages legitimately keep the word
  --    DRUTHION_PLATFORM after M-E — fn_assign_access and fn_is_valid_user_role_assignment
  --    each keep two, and fn_sync_role_holders keeps its one comment and is not touched at
  --    all. Rewriting prose to drive a text counter to zero would be a change nobody
  --    reviewed, so this asserts the thing that actually matters.
  select string_agg(o.signature || ' (' || o.exec_predicates || ')', ', ' order by o.signature) into v_bad
  from _me_post o where o.exec_predicates > 0;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: executable provider predicates remain in admin function bodies: %', v_bad;
  end if;
  raise notice 'Remaining DRUTHION_PLATFORM text (comments and error messages, deliberately preserved): %',
               coalesce((select string_agg(o.signature || '=' || o.code_occurrences, ', ' order by o.signature)
                         from _me_post o where o.code_occurrences > 0), 'none');

  -- 3.1b ── fn_sync_role_holders was not touched --------------------------------
  -- ⚠️ NAMED EXPLICITLY. Its single occurrence is comment-only, it is not an authority
  --    function, and it is not in the manifest. If it ever shows up changed here, the
  --    substitution reached further than its review.
  if to_regprocedure('admin.fn_sync_role_holders(bigint)') is not null then
    select string_agg(l.signature, ', ') into v_bad
    from _me_live l join _me_post o on o.signature = l.signature
    where l.signature = 'admin.fn_sync_role_holders(bigint)' and l.def_hash <> o.def_hash;
    if v_bad is not null then
      raise exception 'POST-CONDITION FAILED: fn_sync_role_holders was modified. Its DRUTHION_PLATFORM mention is comment-only and out of scope.';
    end if;
  end if;

  -- 3.2 ── exactly the four reviewed routines consume the resolver -------------
  -- ⚠️ BOTH DIRECTIONS. Too few means a replacement silently did not take; too many means
  --    something outside the reviewed set now depends on provider identity, which is a
  --    change nobody reviewed even if it looks harmless.
  select string_agg(o.signature, ', ' order by o.signature) into v_bad
  from _me_post o
  where o.calls_resolver
    and not exists (select 1 from _me_targets t where t.signature = o.signature);
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: unexpected consumer(s) of fn_provider_organization_id: %', v_bad;
  end if;
  select string_agg(t.signature, ', ' order by t.signature) into v_bad
  from _me_targets t join _me_post o on o.signature = t.signature
  where not o.calls_resolver;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: reviewed routine(s) do not call the resolver: %', v_bad;
  end if;
  select count(*) into v_n from _me_post o where o.calls_resolver;
  if v_n <> 6 then
    raise exception 'POST-CONDITION FAILED: % admin routine(s) consume the resolver; exactly 6 were reviewed.', v_n;
  end if;

  -- 3.3 ── the resulting bodies are the reviewed ones --------------------------
  select string_agg(o.signature || ' (' || o.def_hash || ' ≠ expected ' || t.post_hash || ')',
                    '; ' order by o.signature) into v_bad
  from _me_targets t join _me_post o on o.signature = t.signature
  where o.def_hash <> t.post_hash;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: post-replacement bodies are not the reviewed ones: %', v_bad;
  end if;

  -- 3.4 ── every independent condition survived --------------------------------
  -- ⚠️ ASSERTED PER ROUTINE, NOT INFERRED FROM THE HASH. A hash proves the body is the
  --    reviewed text; these prove the reviewed text still says what it was supposed to.
  select src into v_src from _me_post where signature = 'admin.fn_user_holds_admin_role(bigint)';
  if not (v_src ~* 'o\.parent_organization_id\s+is\s+null') or not (v_src ~* 'o\.status\s*=\s*true')
     or not (v_src ~* 'r\.role_code\s*=\s*''ADMIN''') or not (v_src ~* 'ur\.status\s*=\s*true')
     or not (v_src ~* 'au\.status\s*=\s*true') then
    raise exception 'POST-CONDITION FAILED: fn_user_holds_admin_role lost a root/status/role conjunct.';
  end if;

  select src into v_src from _me_post where signature = 'admin.fn_is_confirmed_administrator_in_org(bigint)';
  if not (v_src ~* 'o\.parent_organization_id\s+is\s+null') or not (v_src ~* 'o\.status\s*=\s*true')
     or not (v_src ~* 'fn_is_confirmed_administrator\s*\(') then
    raise exception 'POST-CONDITION FAILED: fn_is_confirmed_administrator_in_org lost a root/status/delegation conjunct.';
  end if;

  select src into v_src from _me_post where signature = 'admin.fn_effective_interface_privileges(bigint,bigint)';
  if not (v_src ~* 'a\.application_code\s*=\s*''ROOT''') or not (v_src ~* 'FULL_ACCESS')
     or not (v_src ~* 'rip\.effect\s*=\s*''ALLOW''') or not (v_src ~* 'o\.status\s*=\s*true')
     or not (v_src ~* 'o\.parent_organization_id\s+is\s+null') then
    raise exception 'POST-CONDITION FAILED: fn_effective_interface_privileges lost a ROOT / FULL_ACCESS / ALLOW / root / status conjunct.';
  end if;

  -- 3.5 ── the evaluator's granting and withholding arms are IDENTICAL ---------
  -- ⚠️ THE ASSERTION A SIMPLE OCCURRENCE COUNT CANNOT MAKE. Arm 3 grants the Platform Root
  --    expansion; the closing WHERE withholds it outside active ROOT interfaces. Both are
  --    extracted and normalised for whitespace; two occurrences, one distinct text.
  select count(*), count(distinct regexp_replace(m[1], '\s+', ' ', 'g')) into v_n, v_d
  from _me_post o,
       lateral regexp_matches(o.src, '(select 1 from admin\.organization o\s+where[^)]*)', 'g') m
  where o.signature = 'admin.fn_effective_interface_privileges(bigint,bigint)';
  if v_n <> 2 then
    raise exception 'POST-CONDITION FAILED: the evaluator contains % provider predicate(s); exactly 2 were reviewed (one granting, one withholding).', v_n;
  end if;
  if v_d <> 1 then
    raise exception 'POST-CONDITION FAILED: the evaluator''s granting and withholding provider predicates are NOT identical (% distinct forms). It would grant on one definition of provider and withhold on another.', v_d;
  end if;

  -- 3.6 ── occurrence 6: root still required, status still NOT added -----------
  -- ⚠️ BOTH HALVES. Losing the root test would widen the child picker; gaining a status
  --    test would narrow it. Either is a semantic change, and M-E is allowed neither.
  select src into v_src from _me_post where signature = 'admin.fn_platform_root_organization_picker()';
  if not (v_src ~* 'from\s+admin\.organization\s+r\s+where\s+r\.organization_id\s*=\s*admin\.fn_provider_organization_id\(\)\s*and\s+r\.parent_organization_id\s+is\s+null') then
    raise exception 'POST-CONDITION FAILED: the picker''s child arm no longer requires the provider to be a root.';
  end if;
  if v_src ~* '\mr\.status\m' then
    raise exception 'POST-CONDITION FAILED: the picker''s child arm gained r.status — M-E must preserve today''s root-required / active-not-required semantics for that arm, not fix them.';
  end if;
  if not (v_src ~* 'o\.status\s*=\s*true') or not (v_src ~* 'o\.parent_organization_id\s+is\s+null')
     or not (v_src ~* 'fn_is_confirmed_administrator\s*\(') then
    raise exception 'POST-CONDITION FAILED: the picker lost its own status / root / administrator conjunct.';
  end if;

  -- 3.7 ── shape preserved on the four ------------------------------------------
  select string_agg(o.signature, ', ' order by o.signature) into v_bad
  from _me_targets t join _me_post o on o.signature = t.signature
  join _me_live l on l.signature = t.signature
  where o.owner <> l.owner or o.secdef is distinct from l.secdef
     or o.volatility <> l.volatility or o.config <> l.config;
  if v_bad is not null then
    raise exception 'POST-CONDITION FAILED: owner, SECURITY DEFINER, volatility or search_path changed on: %', v_bad;
  end if;

  -- 3.8 ── ACLs: not one function in admin moved --------------------------------
  -- ⚠️ THE WHOLE SCHEMA, HASHED BEFORE THE REPLACEMENTS. CREATE OR REPLACE preserves
  --    proacl, but "preserves" is a claim about PostgreSQL, not about this file — a stray
  --    DROP or GRANT would be invisible to every other check here.
  select * into v_pre from _me_surface;
  if (select md5(coalesce(string_agg(o.signature||'|'||o.raw_acl, E'\n' order by o.signature), ''))
        from _me_post o) <> v_pre.fn_acl_hash then
    select string_agg(l.signature || ' (' || l.raw_acl || ' → ' || o.raw_acl || ')', '; ' order by l.signature)
      into v_bad
    from _me_live l join _me_post o on o.signature = l.signature
    where l.raw_acl <> o.raw_acl;
    raise exception 'POST-CONDITION FAILED: a function ACL in admin changed: %', coalesce(v_bad, '(set membership changed)');
  end if;

  -- 3.9 ── policies, default privileges, table grants, population --------------
  if (select count(*) from _me_post) <> v_pre.fn_count then
    raise exception 'POST-CONDITION FAILED: the number of functions in admin changed (% → %).',
                    v_pre.fn_count, (select count(*) from _me_post);
  end if;
  if (select count(*) from pg_policies) <> v_pre.policy_count then
    raise exception 'POST-CONDITION FAILED: the number of RLS policies changed (% → %). A DROP ... CASCADE would do exactly this.',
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

  -- 3.10 ── the provider marker and the hierarchy were not touched -------------
  if (select count(*) from admin.platform_provider) <> v_pre.marker_rows
     or (select organization_id from admin.platform_provider) is distinct from v_pre.provider_org_id then
    raise exception 'POST-CONDITION FAILED: the provider marker changed. M-E rewires callers; it never writes the marker.';
  end if;

  -- 3.11 ── authority still resolves to the same organization ------------------
  -- ⚠️ THE BEHAVIOURAL CLAIM, NOT A TEXTUAL ONE. The code and the marker agreed at
  --    preflight; they must still agree now, or the rewire moved authority.
  if (select organization_id from admin.platform_provider)
     is distinct from (select o.organization_id from admin.organization o
                        where o.organization_code = 'DRUTHION_PLATFORM'
                          and o.parent_organization_id is null and o.status = true) then
    raise exception 'POST-CONDITION FAILED: the marker and the DRUTHION_PLATFORM active root no longer identify the same organization.';
  end if;

  raise notice 'M-E applied. Eight executable provider predicates across six routines now read identity from the marker; zero executable DRUTHION_PLATFORM predicates remain; six routines consume the resolver; fn_sync_role_holders untouched; every ACL, policy and default privilege unchanged.';
end $post$;

commit;

notify pgrst, 'reload schema';

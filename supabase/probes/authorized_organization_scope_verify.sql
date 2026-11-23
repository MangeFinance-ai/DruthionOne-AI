-- ═══════════════════════════════════════════════════════════════════════════════
-- M-B verification — authorized organization scope. READ ONLY.
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Verifies supabase/migrations/20260927200200_authorized_organization_scope.sql.
--
-- SECTION 1 creates nothing and changes nothing: catalog reads, one call of the
-- function as whoever is running it, and static analysis of the installed body. It is
-- wrapped in BEGIN … ROLLBACK with SET LOCAL TRANSACTION READ ONLY, so even an edited
-- statement cannot commit. Safe to paste into the Supabase SQL Editor.
--
-- ⚠️ ONE RESULT SET. The Supabase SQL Editor shows only the LAST result set of a
--    multi-statement script, so a probe written as twenty SELECTs displays one answer and
--    silently discards nineteen. Every check is a row in a single UNION ALL.
--
-- ⚠️ SECTION 1 CANNOT TEST BEHAVIOUR, AND SAYING SO IS PART OF THE CONTRACT.
--    fn_authorized_organizations() derives its caller from auth.uid(). Proving what it
--    returns for A_OWNER, for a plain member, or across a cyclic hierarchy requires
--    BEING those users and MUTATING the hierarchy. Neither is acceptable against
--    production. SECTION 1 therefore proves the contract — signature, security posture,
--    grants, and the structural properties of the installed body — and SECTION 2 carries
--    the behavioural matrix as a self-contained harness for a disposable database.
--
-- Output columns:  seq | verdict | check | expected | actual
--   PASS  decided, and the answer is the intended one
--   FAIL  decided, and the answer is wrong
--   INFO  reports a value rather than judging it, or could not decide
--         ⚠️ INFO IS NOT PASS.
--
-- USAGE
--   Supabase SQL Editor: paste SECTION 1. SECTION 2 is inert (fully commented).
--   psql:                psql "$DATABASE_URL" -f supabase/probes/authorized_organization_scope_verify.sql

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 1 — live-safe.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
set local transaction read only;

with

obj as (
  select to_regprocedure('admin.fn_authorized_organizations()') as fn_oid
),

body as (
  select p.prosrc                                    as src,
         p.prosecdef                                 as secdef,
         p.provolatile                               as volat,
         p.proretset                                 as retset,
         p.proowner::regrole::text                   as owner,
         p.proconfig                                 as config,
         pg_get_function_result(p.oid)               as result_type
  from pg_proc p, obj where p.oid = obj.fn_oid
),

-- ⚠️ THE NEW FUNCTION IS CALLED THROUGH query_to_xml, NOT DIRECTLY. PostgreSQL resolves
--    function names at PARSE time, so a direct call makes this entire probe die with
--    "function does not exist" on a database where M-B is not applied -- the case it
--    most needs to report. (Measured on M-A's probe, which did exactly that.)
live as (
  select
    case when o.fn_oid is null then null else
      (xpath('/e/row/c/text()', ('<e>' || query_to_xml(
        'select count(*) as c from admin.fn_authorized_organizations()', false, true, '')::text || '</e>')::xml))[1]::text::bigint
    end as row_count,
    (xpath('/e/row/c/text()', ('<e>' || query_to_xml(
      'select admin.fn_caller_user_id() as c', false, true, '')::text || '</e>')::xml))[1]::text::bigint as caller_user_id
  from obj o
),

-- the twelve functions M-B must not have touched
authority(signature, fn_oid) as (
  values ('admin.fn_user_holds_admin_role(bigint)',                 to_regprocedure('admin.fn_user_holds_admin_role(bigint)')),
         ('admin.fn_is_confirmed_administrator()',                  to_regprocedure('admin.fn_is_confirmed_administrator()')),
         ('admin.fn_is_confirmed_administrator_in_org(bigint)',     to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)')),
         ('admin.fn_effective_interface_privileges(bigint,bigint)', to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)')),
         ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)', to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)')),
         ('admin.fn_platform_root_organization_picker()',           to_regprocedure('admin.fn_platform_root_organization_picker()')),
         ('admin.fn_can_access_organization(bigint)',               to_regprocedure('admin.fn_can_access_organization(bigint)')),
         ('admin.fn_can_create_organization(bigint)',               to_regprocedure('admin.fn_can_create_organization(bigint)')),
         ('admin.fn_can_update_organization(bigint,bigint)',        to_regprocedure('admin.fn_can_update_organization(bigint,bigint)')),
         ('admin.fn_can_delete_organization(bigint)',               to_regprocedure('admin.fn_can_delete_organization(bigint)')),
         ('admin.fn_caller_user_id()',                              to_regprocedure('admin.fn_caller_user_id()')),
         ('admin.fn_provider_organization_id()',                    to_regprocedure('admin.fn_provider_organization_id()'))
),

code_occurrences as (
  select coalesce(sum((length(p.prosrc) - length(replace(p.prosrc, 'DRUTHION_PLATFORM', '')))
                      / length('DRUTHION_PLATFORM')), 0)::int as n
  from authority a join pg_proc p on p.oid = a.fn_oid
  where a.signature in ('admin.fn_user_holds_admin_role(bigint)',
                        'admin.fn_is_confirmed_administrator()',
                        'admin.fn_is_confirmed_administrator_in_org(bigint)',
                        'admin.fn_effective_interface_privileges(bigint,bigint)',
                        'admin.fn_platform_root_organization_picker()',
                        'admin.fn_can_access_organization(bigint)')
),

-- ⚠️ THE NAMED CONSUMER SET, NOT JUST A COUNT. OH-2 is the first intentional
--    consumer of this primitive, and "one consumer" is only the right answer while
--    that one consumer is the reviewed one. A count alone would pass just as happily
--    if OH-2 were absent and something nobody reviewed had taken its place.
--
-- ⚠️ ROUTINE BODIES ARE COMMENT-STRIPPED FIRST. Several reviewed bodies discuss this
--    function in prose; a comment that names it is not a consumer of it. Views and
--    policies are matched on their rendered definitions, where there is nothing to
--    strip -- and either of those consuming it at all would be a finding, because the
--    non-circularity invariant is the reason it must not be called from a policy.
consumer_set as (
  select p.oid::regprocedure::text as sig
  from pg_proc p
  join pg_namespace n on n.oid = p.pronamespace, obj
  where p.oid is distinct from obj.fn_oid
    and n.nspname not in ('pg_catalog','information_schema')
    and p.prokind in ('f','p')
    and regexp_replace(regexp_replace(p.prosrc, '/\*.*?\*/', ' ', 'gs'),
                       '--[^' || chr(10) || ']*', ' ', 'g') ~ '\mfn_authorized_organizations\M'
  union all
  select 'view ' || schemaname || '.' || viewname
  from pg_views
  where schemaname not in ('pg_catalog','information_schema')
    and definition ~* '\yfn_authorized_organizations\y'
  union all
  select 'policy ' || policyname || ' on ' || schemaname || '.' || tablename
  from pg_policies
  where coalesce(qual,'') ~* '\yfn_authorized_organizations\y'
     or coalesce(with_check,'') ~* '\yfn_authorized_organizations\y'
),

consumer_verdict as (
  select
    count(*) filter (where cs.sig = 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)')      as reviewed,
    count(*) filter (where cs.sig is distinct from 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)') as unexpected,
    coalesce(string_agg(cs.sig, ', ' order by cs.sig)
             filter (where cs.sig is distinct from 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)'), '') as unexpected_list
  from consumer_set cs
),

consumers as (
  select count(*)::int as n from (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace, obj
     where p.oid is distinct from obj.fn_oid
       and n.nspname not in ('pg_catalog','information_schema')
       and p.prosrc ~* '\yfn_authorized_organizations\y'
    union all
    select 1 from pg_views where schemaname not in ('pg_catalog','information_schema')
       and definition ~* '\yfn_authorized_organizations\y'
    union all
    select 1 from pg_policies
     where coalesce(qual,'') ~* '\yfn_authorized_organizations\y'
        or coalesce(with_check,'') ~* '\yfn_authorized_organizations\y'
  ) s
),

checks(seq, check_name, expected, actual) as (

-- ══ A. EXISTENCE AND SIGNATURE ═══════════════════════════════════════════════
            select  1, 'admin.fn_authorized_organizations() exists',
                       'yes',
                       case when (select fn_oid from obj) is not null then 'yes' else 'NO' end

  union all select  2, 'Exactly one routine named fn_authorized_organizations (no overloads)',
                       '1',
                       (select count(*)::text from pg_proc p join pg_namespace n on n.oid = p.pronamespace
                        where n.nspname = 'admin' and p.proname = 'fn_authorized_organizations')

-- ⚠️ THE ABSENCE OF ARGUMENTS IS A SECURITY PROPERTY, NOT AN ERGONOMIC ONE.
--    D2's standing rule is that a browser-supplied user_id must never itself establish
--    authority. A zero-argument function has nothing to forge from a request body.
  union all select  3, 'Takes NO arguments — caller identity cannot be supplied by the client',
                       '0 arguments',
                       coalesce((select p.pronargs::text || ' arguments' from pg_proc p, obj where p.oid = obj.fn_oid), 'n/a')

  union all select  4, 'Returns the agreed column set',
                       'organization_id, parent_organization_id, organization_code, organization_name, status, depth, scope_source, anchor_organization_id',
                       coalesce((select string_agg(x.name, ', ' order by x.ord)
                                 from body b,
                                 lateral (select unnest(p.proargnames) as name,
                                                 generate_subscripts(p.proargnames,1) as ord
                                          from pg_proc p, obj where p.oid = obj.fn_oid) x), 'n/a')

  union all select  5, 'Return types match the live admin.organization columns',
                       'code/name are character varying',
                       coalesce((select case when b.result_type like '%organization_code character varying%'
                                              and b.result_type like '%organization_name character varying%'
                                             then 'code/name are character varying'
                                        else 'MISMATCH: ' || b.result_type end from body b), 'n/a')

-- ══ B. SECURITY POSTURE ══════════════════════════════════════════════════════
  union all select  6, 'SECURITY DEFINER',
                       'yes',
                       coalesce((select case when b.secdef then 'yes' else 'NO — SECURITY INVOKER' end from body b), 'n/a')

  union all select  7, 'STABLE (safe to call from a policy; not VOLATILE)',
                       'stable',
                       coalesce((select case b.volat when 's' then 'stable' when 'i' then 'immutable' else 'VOLATILE' end from body b), 'n/a')

  union all select  8, 'search_path is pinned',
                       'pinned',
                       coalesce((select case when b.config is not null
                                              and exists (select 1 from unnest(b.config) c where c like 'search\_path=%')
                                             then 'pinned' else 'NOT PINNED' end from body b), 'n/a')

-- ⚠️ THE OWNER MATTERS BECAUSE A SECURITY DEFINER FUNCTION EXECUTES AS ITS OWNER.
--    An unexpected owner means it runs with unexpected authority.
  union all select  9, 'Owned by the owner of schema admin',
                       coalesce((select n.nspowner::regrole::text from pg_namespace n where n.nspname = 'admin'), 'n/a'),
                       coalesce((select b.owner from body b), 'n/a')

  union all select 10, 'authenticated CAN execute (Organization Hub is the intended caller)',
                       'yes',
                       case when (select fn_oid from obj) is null then 'n/a'
                            when has_function_privilege('authenticated', (select fn_oid from obj), 'EXECUTE') then 'yes'
                            else 'NO — Organization Hub would get a permission error' end

  union all select 11, 'anon CANNOT execute',
                       'no',
                       case when (select fn_oid from obj) is null then 'n/a'
                            when has_function_privilege('anon', (select fn_oid from obj), 'EXECUTE') then 'CAN EXECUTE' else 'no' end

  union all select 12, 'PUBLIC CANNOT execute',
                       'no',
                       case when (select fn_oid from obj) is null then 'n/a'
                            when has_function_privilege('public', (select fn_oid from obj), 'EXECUTE') then 'CAN EXECUTE' else 'no' end

-- ⚠️ CHECK 13 IS THE M-A LESSON AS A STANDING TEST. Schema-level default privileges
--    grant service_role EXECUTE on every function created in schema admin, at CREATE
--    time, with no GRANT statement anywhere. M-A did not revoke it, its post-conditions
--    did not check it, and live verification found the grant. M-B revokes explicitly.
--    service_role has no auth.uid(), so this function would return zero rows for it in
--    any case -- the grant would be surface with no caller.
  union all select 13, 'service_role CANNOT execute (schema default privileges grant it; M-B revokes)',
                       'no',
                       case when (select fn_oid from obj) is null then 'n/a'
                            when not exists (select 1 from pg_roles where rolname = 'service_role') then 'n/a — role absent'
                            when has_function_privilege('service_role', (select fn_oid from obj), 'EXECUTE') then 'CAN EXECUTE'
                            else 'no' end

-- ══ C. THE NON-CIRCULAR INVARIANT, PROVED FROM THE INSTALLED BODY ════════════
-- ⚠️ STATIC ANALYSIS OF prosrc IS THE ONLY WAY TO PROVE THIS WITHOUT IMPERSONATION,
--    AND IT IS WORTH DOING. The invariant is that the privilege oracle is called once
--    per anchor CANDIDATE and never inside the recursive walk. A future edit that moved
--    the call into the walk would reintroduce the mutual recursion D2-00c identified.
--    Exactly one textual occurrence is the signature of the correct shape.
  union all select 14, 'The privilege oracle is called exactly ONCE in the body (anchor test only)',
                       '1 occurrence(s)',
                       coalesce((select ((length(b.src) - length(replace(b.src, 'fn_has_interface_privilege_in_org', '')))
                                         / length('fn_has_interface_privilege_in_org'))::text || ' occurrence(s)'
                                 from body b), 'n/a')

  union all select 15, 'The body does NOT call itself (no self-recursion into layer 2)',
                       'no self-reference',
                       coalesce((select case when b.src ~* '\yfn_authorized_organizations\y'
                                             then 'SELF-REFERENCE PRESENT' else 'no self-reference' end from body b), 'n/a')

  union all select 16, 'Cycle safety is PATH-based (a visited array), not depth-only',
                       'visited-path guard present',
                       coalesce((select case when b.src ~* 'visited' and b.src ~* 'array_append'
                                             then 'visited-path guard present'
                                        else 'ABSENT — a depth-only guard walks a cycle repeatedly' end from body b), 'n/a')

  union all select 17, 'A depth ceiling exists as a SECONDARY bound',
                       'present',
                       coalesce((select case when b.src ~* 'depth\s*<\s*[0-9]+' then 'present' else 'ABSENT' end from body b), 'n/a')

-- ⚠️ THE INACTIVE FILTER MUST BE IN THE RECURSIVE STEP, NOT THE FINAL PROJECTION.
--    Filtering at the end would emit an active grandchild whose parent is inactive --
--    the exact case the requirement singles out. Its presence on the joined child is
--    what stops the branch.
  union all select 18, 'The recursive step filters child.status (an inactive node blocks its branch)',
                       'present',
                       coalesce((select case when b.src ~* 'child\.status' then 'present' else 'ABSENT' end from body b), 'n/a')

-- ══ D. BEHAVIOUR NEUTRALITY ══════════════════════════════════════════════════
  union all select 19, 'All twelve baselined functions still exist',
                       '12',
                       (select count(*)::text from authority a join pg_proc p on p.oid = a.fn_oid)

-- ⚠️ UPDATED BY M-E. M-B rewired none and expected 6; M-E rewired all six to the trusted
--    marker, so zero is the post-M-E answer and any non-zero value is a regression.
  union all select 20, 'Executable provider-code authority predicates across the reviewed authority bodies (M-E rewired all eight)',
                       '0',
                       (select n::text from code_occurrences)

  union all select 21, 'Definition hashes of the twelve baselined functions (record and compare across runs)',
                       'unchanged between runs',
                       -- CRLF/LF-normalised, matching M-E and the M-A probe; raw and
                       -- normalised definition hashes are never mixed across this repo.
                       coalesce((select string_agg(a.signature || '='
                                   || left(md5(replace(replace(pg_get_functiondef(p.oid), E'\r\n', E'\n'), E'\r', E'\n')), 8),
                                   '  ' order by a.signature)
                                 from authority a join pg_proc p on p.oid = a.fn_oid), 'n/a')

  union all select 22, 'No policy anywhere references fn_authorized_organizations',
                       '0 policies',
                       (select count(*)::text || ' policies' from pg_policies
                        where coalesce(qual,'') ~* '\yfn_authorized_organizations\y'
                           or coalesce(with_check,'') ~* '\yfn_authorized_organizations\y')

-- ⚠️ THE ORGANIZATION HUB SLICE HAS LANDED, AND THIS CHECK CHANGED WITH IT — which is
--    exactly what the M-B version of it said would have to happen, rather than being
--    relaxed in advance. OH-2's fn_create_descendant_organization is the FIRST reviewed
--    consumer of this primitive: it asks the scope function which organizations the
--    caller may administer and on what basis, then tests ORGANIZATIONS/CREATE at the
--    anchor that scope row names.
--
-- ⚠️ THE SET IS ASSERTED BY NAME, NOT COUNTED. Three different failures are
--    distinguished, because they mean three different things:
--      OH-2 absent          -> the slice is not applied, or the wrapper was replaced
--      an unexpected sig    -> something nobody reviewed now consumes the primitive
--      a view or a policy   -> the non-circularity invariant is at risk; layer 1 must
--                              never reach layer 2, which is why this may not be called
--                              from an RLS policy at all
  union all select 23, 'Exactly one reviewed routine consumes fn_authorized_organizations — OH-2''s fn_create_descendant_organization, its first consumer',
                       '1 consumer',
                       (select case
                                 when v.reviewed = 0 and v.unexpected = 0
                                   then 'NO CONSUMERS — OH-2''s fn_create_descendant_organization is missing'
                                 when v.reviewed = 0
                                   then 'OH-2 MISSING, and ' || v.unexpected::text || ' unreviewed consumer(s): ' || v.unexpected_list
                                 when v.unexpected > 0
                                   then (v.reviewed + v.unexpected)::text || ' consumers, ' || v.unexpected::text
                                        || ' unexpected: ' || v.unexpected_list
                                 when v.reviewed = 1 then '1 consumer'
                                 else v.reviewed::text || ' consumers — fn_create_descendant_organization is duplicated'
                               end
                        from consumer_verdict v)

-- ══ E. M-A IS INTACT ═════════════════════════════════════════════════════════
  union all select 24, 'M-A provider identity still resolves to the DRUTHION_PLATFORM root',
                       'agree',
                       case when to_regclass('admin.platform_provider') is null then 'n/a — M-A not applied'
                            when (xpath('/e/row/c/text()', ('<e>' || query_to_xml(
                                   'select admin.fn_provider_organization_id() as c', false, true, '')::text || '</e>')::xml))[1]::text::bigint
                                 is not distinct from (select o.organization_id from admin.organization o
                                                        where o.organization_code = 'DRUTHION_PLATFORM'
                                                          and o.parent_organization_id is null and o.status = true)
                            then 'agree' else 'DISAGREE' end

  union all select 25, 'The M-A ACL correction still holds (service_role has no provider access)',
                       'none',
                       case when to_regclass('admin.platform_provider') is null then 'n/a — M-A not applied'
                            when not exists (select 1 from pg_roles where rolname = 'service_role') then 'n/a — role absent'
                            when has_table_privilege('service_role','admin.platform_provider','SELECT')
                              or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE')
                            then 'REGRESSED' else 'none' end

-- ══ F. CALLER CONTEXT ════════════════════════════════════════════════════════
-- ⚠️ FAIL-CLOSED IS ASSERTED ONLY WHERE IT CAN BE. In a session with no auth.uid()
--    (the SQL Editor, psql, a migration) fn_caller_user_id() is NULL, every arm matches
--    nothing, and the correct answer is zero rows -- not every row. Where a caller IS
--    resolvable the count is reported as INFO rather than judged, because this probe
--    does not know what that particular user is entitled to.
  union all select 26, 'Caller resolved by this session',
                       'reported',
                       coalesce((select 'user_id ' || l.caller_user_id::text from live l where l.caller_user_id is not null),
                                'none — no auth.uid() in this session')

  union all select 27, 'With no resolvable caller the function returns ZERO rows (fails closed)',
                       '0 rows',
                       case when (select fn_oid from obj) is null then 'n/a'
                            when (select caller_user_id from live) is not null
                                 then 'n/a — a caller IS resolvable here; returned '
                                      || coalesce((select row_count::text from live), '?') || ' row(s)'
                            when coalesce((select row_count from live), -1) = 0 then '0 rows'
                            else 'FAILED OPEN — returned ' || coalesce((select row_count::text from live), '?') || ' row(s)'
                       end

-- ══ G. TEST THE TEST ═════════════════════════════════════════════════════════
-- ⚠️ CHECKS 11-13 WOULD ALL PASS ON A DATABASE WHERE has_function_privilege ALWAYS
--    ANSWERED false. This proves the mechanism can return the other answer in this
--    session, on this database. INFO because it reports a fact rather than judging M-B.
  union all select 28, 'Counterfactual: has_function_privilege CAN return true here',
                       'true — proves checks 11-13 can fail',
                       case when to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then 'n/a'
                            when has_function_privilege('authenticated','admin.fn_has_interface_privilege_in_org(bigint,text[],text)','EXECUTE')
                            then 'true — proves checks 11-13 can fail'
                            else 'false — checks 11-13 are inconclusive in this session' end

  union all select 29, 'Counterfactual: the body text IS readable (checks 14-18 are not vacuous)',
                       'readable',
                       coalesce((select case when length(b.src) > 500 then 'readable' else 'SUSPICIOUSLY SHORT' end from body b), 'n/a')

  union all select 30, 'Active ORGANIZATIONS interfaces / active READ privileges (anchor test is satisfiable)',
                       'at least 1 / exactly 1',
                       (select count(*)::text from admin.application_interface ai
                         where ai.interface_code = 'ORGANIZATIONS' and ai.status = true)
                       || ' / ' ||
                       (select count(*)::text from admin.privilege pr
                         where pr.privilege_code = 'READ' and pr.status = true)
)

select c.seq,
       case
         when c.seq in (21, 26, 28, 29)                 then 'INFO'
         when c.actual is null or c.actual like 'n/a%'  then 'INFO'
         when c.seq = 22 then case when c.actual = '0 policies'     then 'PASS' else 'FAIL' end
         when c.seq = 23 then case when c.actual = '1 consumer'      then 'PASS' else 'FAIL' end
         when c.seq = 30 then case when split_part(c.actual,' / ',1)::int >= 1
                                    and split_part(c.actual,' / ',2) = '1' then 'PASS' else 'FAIL' end
         when c.actual = c.expected                     then 'PASS'
         else 'FAIL'
       end                                              as verdict,
       c.check_name                                     as check,
       c.expected,
       c.actual
from checks c
order by c.seq;

rollback;

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 2 — ⚠️⚠️  DISPOSABLE DATABASE ONLY.  DO NOT RUN AGAINST SUPABASE.  ⚠️⚠️
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ COMMENTED OUT, AND IT STAYS THAT WAY IN THE REPOSITORY. It CREATES organizations,
--    users, roles and grants, MUTATES the hierarchy into a cycle, and deactivates a
--    branch. It rolls back — but "it rolls back" is not a reason to run it in
--    production: it takes write locks on admin.organization, fires whatever triggers and
--    audit stamping are attached, and consumes sequence values that are not returned.
--    These are structural questions, and structural questions are answered on a copy.
--
-- ⚠️ IT BUILDS ITS OWN WORLD RATHER THAN ASSUMING ONE. It does not depend on which
--    organizations or users happen to exist, so it produces the same verdicts on an
--    empty schema or on a restored production dump.
--
-- It also needs to BE each test caller. On Supabase, auth.uid() reads the JWT; on a
-- disposable instance, replace it with a GUC-backed stand-in first:
--
--   create or replace function auth.uid() returns uuid language sql stable as
--   $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
--
-- ⚠️ THAT REPLACEMENT IS ITSELF A REASON THIS CANNOT RUN LIVE. It redefines an auth
--    schema function. On a throwaway instance that is fine; anywhere else it is not.
--
-- THE WORLD IT BUILDS
--
--     1 PROVIDER_ROOT (active)                     <- DRUTHION_PLATFORM stand-in
--     ├── 2 ORG_A (active)
--     │   ├── 3 ORG_A_IN (active)
--     │   │   └── 4 ORG_A_IN_DEEP (active)
--     │   └── 5 ORG_A_DEAD (INACTIVE)
--     │       └── 6 ORG_A_DEAD_LIVE (active)        <- must never be reachable
--     └── 7 ORG_B (active)
--         └── 8 ORG_B_IN (active)
--     9 OTHER_ROOT (active, unrelated)
--     └── 10 OTHER_CHILD (active)
--
--   u1 platform admin   global ADMIN role held IN the provider organization
--   u2 A_OWNER          membership + ORGANIZATIONS/READ in ORG_A only
--   u3 PLAIN_MEMBER     membership in ORG_A, no ORGANIZATIONS privilege anywhere
--   u4 MULTI_ANCHOR     anchored at BOTH ORG_A and ORG_A_IN; duplicate membership rows
--   u5 ROLE_ONLY        a user_role row in ORG_B, no membership, no ORGANIZATIONS/READ
--   u6 ANCHOR+MEMBER    membership AND ORGANIZATIONS/READ in ORG_B
--   u7 INACTIVE_MEMBER  a membership row with status = false
--
-- THE FIFTEEN CASES, AND THE EXPECTED ANSWER FOR EACH
--
--   1  u1  provider sees the COMPLETE hierarchy, all 10, including the inactive
--          ORG_A_DEAD and ORG_A_DEAD_LIVE, every row scope_source = PROVIDER
--   2  u3  membership returns SELF ONLY: exactly ORG_A/MEMBERSHIP. No children.
--   3  u2  the anchor appears: ORG_A/ADMIN_ANCHOR/depth 0/anchor = ORG_A
--   4  u2  active descendants appear WITHOUT any descendant assignment:
--          ORG_A_IN/SUBTREE/depth 1 and ORG_A_IN_DEEP/SUBTREE/depth 2
--   5  u2  the sibling ORG_B and its child ORG_B_IN are ABSENT
--   6  u2  the unrelated OTHER_ROOT / OTHER_CHILD are ABSENT
--   7  u2  the ancestor PROVIDER_ROOT is ABSENT — propagation is downward only
--   8  u2  the inactive ORG_A_DEAD is ABSENT
--   9  u2  the ACTIVE ORG_A_DEAD_LIVE beneath it is ABSENT
--          ⚠️ 8 AND 9 ARE DIFFERENT TESTS. A naive implementation that filtered
--             status only in the final projection passes 8 and fails 9.
--  10  u4  two anchors deduplicate: exactly one row per organization, and
--          ORG_A_IN_DEEP is attributed to the NEARER anchor (ORG_A_IN, depth 1),
--          not the farther one (ORG_A, depth 2)
--  11  u6  ADMIN_ANCHOR beats MEMBERSHIP for ORG_B — one row, not two
--  12  u4  ADMIN_ANCHOR beats SUBTREE for ORG_A_IN — it is both, and the documented
--          precedence PROVIDER > ADMIN_ANCHOR > SUBTREE > MEMBERSHIP resolves it
--  13      with the hierarchy corrupted into a cycle (ORG_A's parent set to
--          ORG_A_IN_DEEP, so 2 -> 3 -> 4 -> 2), u2's call TERMINATES and returns
--          exactly 3 rows for 3 organizations with correct depths
--          ⚠️ MEASURED CONTRAST: the same walk with a `depth < 32` guard and no
--             visited path emits 33 rows for those 3 organizations — it laps the
--             cycle eleven times before the ceiling stops it. That is why the guard
--             is path-based and the ceiling is only a secondary bound.
--  14      an unauthenticated caller (test.uid unset) gets ZERO rows — fails closed
--  15  u5  a bare user_role row is NOT membership: ROLE_ONLY gets ZERO rows,
--          per the standing rule that user_role alone is not membership authorization
--
-- HOW TO RUN
--   1. Restore a dump, or build a schema, on a throwaway PostgreSQL 17 instance.
--   2. Apply 20260927200000, 20260927200100 and 20260927200200 there.
--   3. Replace auth.uid() as shown above.
--   4. Uncomment the harness kept alongside this file and run it.
--   5. Throw the instance away.
--
-- The harness is maintained as scripts/probes/mb_behaviour_matrix.sql rather than
-- inlined here, because a 200-line commented block is a block nobody reads and nobody
-- keeps current. SECTION 1 is what runs against production; the matrix is what runs
-- in review, and its fifteen expected answers are stated above so a reviewer can
-- re-derive them without running anything.
-- ═══════════════════════════════════════════════════════════════════════════════

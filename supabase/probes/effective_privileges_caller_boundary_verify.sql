-- ═══════════════════════════════════════════════════════════════════════════════
-- M-C verification — effective interface privilege caller boundary. READ ONLY.
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Verifies BOTH halves of the privilege-evaluator boundary:
--   supabase/migrations/20260927200300_effective_privileges_caller_boundary.sql   (M-C)
--   supabase/migrations/20260927200400_impersonation_scope_caller_boundary.sql    (M-C1)
--
-- ⚠️ THE "ONLY ONE CALLER" MODEL THIS PROBE SHIPPED WITH WAS WRONG, TWICE OVER.
--    Check 14 originally asserted that exactly one routine references the evaluator.
--    Live inspection disproved it: FIVE routines name it, four of them legitimately --
--    fn_has_interface_privilege_in_org, fn_has_any_interface_privilege,
--    fn_impersonation_scope and fn_start_impersonation_session -- and the fifth,
--    fn_is_valid_user_role_assignment, only MENTIONS it in a comment and never calls
--    it. Counting bare name occurrences made a comment look like a call, and a correct
--    architecture look like a regression.
--
--    The question that actually matters is not "how many callers" but:
--    **is there any client-callable routine that reaches the evaluator with a
--    caller-supplied identity it never validates?** That is what check 14 asks now.
--
-- Creates nothing, changes nothing. Catalog reads and static analysis only, wrapped in
-- BEGIN … ROLLBACK with SET LOCAL TRANSACTION READ ONLY. Safe for the Supabase SQL Editor.
--
-- ⚠️ ONE RESULT SET. The SQL Editor shows only the LAST result set of a multi-statement
--    script, so every check is a row in a single UNION ALL.
--
-- ⚠️ THIS PROBE DOES NOT ATTEMPT THE EXPLOIT. Confirming the boundary by calling the
--    function as `authenticated` would mean SET ROLE inside a production session, and a
--    successful call would itself be the disclosure. The boundary is proved from the
--    ACL, which is the thing that actually enforces it; the exploit and its closure are
--    demonstrated on a disposable fixture (see SECTION 2).
--
-- Output columns:  seq | verdict | check | expected | actual
--   PASS  decided, and the answer is the intended one
--   FAIL  decided, and the answer is wrong
--   INFO  reports a value rather than judging it   ⚠️ INFO IS NOT PASS.
--
-- USAGE
--   Supabase SQL Editor: paste SECTION 1. SECTION 2 is inert (fully commented).
--   psql:                psql "$DATABASE_URL" -f supabase/probes/effective_privileges_caller_boundary_verify.sql

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 1 — live-safe.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
set local transaction read only;

with

obj as (
  select to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)') as eval_oid,
         to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') as wrap_oid,
         to_regprocedure('admin.fn_authorized_organizations()') as mb_oid,
         to_regprocedure('admin.fn_all_active_interfaces_as_grants(bigint)') as grants_oid
),

evaluator as (
  select p.prosrc as src, p.prosecdef as secdef, p.provolatile as volat,
         p.proowner::regrole::text as owner,
         coalesce(array_to_string(p.proacl, ' '), '(default: PUBLIC EXECUTE)') as acl,
         -- ⚠️ ONE NORMALIZED COPY, USED AS THE SINGLE BASE FOR BOTH COUNTS IN CHECK 19.
         --    The first attempt counted one substring against the RAW body and the other
         --    against the whitespace-normalized body -- two different bases, so the
         --    totals could never agree and the check reported FAIL on correct code.
         lower(regexp_replace(p.prosrc, '\s+', ' ', 'g')) as norm
  from pg_proc p, obj where p.oid = obj.eval_oid
),

wrapper as (
  select p.prosecdef as secdef, p.proowner::regrole::text as owner
  from pg_proc p, obj where p.oid = obj.wrap_oid
),

-- ⚠️ A CALL, NOT A MENTION. `\yfn_effective_interface_privileges\s*\(` requires an
--    opening parenthesis after the name, which prose does not have. This is what
--    separates fn_is_valid_user_role_assignment (comment only) from the four real
--    callers. It is a conservative screen, not a parser: a call inside a block comment
--    would still match, and one built by dynamic SQL would not.
evaluator_callers as (
  select p.oid,
         p.oid::regprocedure::text as sig,
         p.prosecdef,
         p.proowner::regrole::text as owner,
         -- does the routine establish WHOSE privileges it may resolve, from the session?
         (p.prosrc ~* '\yauth\.uid\s*\(' or p.prosrc ~* '\yfn_caller_user_id\s*\(') as derives_caller,
         -- can any client role reach it?
         (has_function_privilege('authenticated', p.oid, 'EXECUTE')
          or has_function_privilege('anon', p.oid, 'EXECUTE')
          or has_function_privilege('public', p.oid, 'EXECUTE')
          or (exists (select 1 from pg_roles where rolname='service_role')
              and has_function_privilege('service_role', p.oid, 'EXECUTE'))) as client_callable,
         -- a caller-supplied identity parameter is what turns a helper into an oracle
         exists (select 1 from unnest(coalesce(p.proargnames, array[]::text[])) an
                  where an ~* 'user_id') as takes_user_id
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace, obj
  where p.oid <> obj.eval_oid
    and n.nspname not in ('pg_catalog','information_schema')
    and p.prosrc ~* '\yfn_effective_interface_privileges\s*\('
),

-- ⚠️ THE CHECK THAT MATTERS. A routine is an EXPOSED ORACLE when a client role can
--    execute it, it reaches the evaluator, and it never establishes whose privileges it
--    is allowed to resolve. fn_impersonation_scope was exactly this shape before M-C1:
--    two caller-supplied user ids, no auth.uid(), and A n A = A returns one user's
--    complete privilege set.
exposed_oracles as (
  select count(*)::int as n,
         coalesce(string_agg(c.sig, ', ' order by c.sig), '') as who
  from evaluator_callers c
  where c.client_callable and not c.derives_caller
),

-- Client-reachable callers that DO derive their caller but still accept a user-id
-- parameter. Not a failure -- fn_start_impersonation_session legitimately takes a
-- target id and validates it -- but the list a reviewer should read.
guarded_but_parameterized as (
  select coalesce(string_agg(c.sig, ', ' order by c.sig), '(none)') as who
  from evaluator_callers c
  where c.client_callable and c.derives_caller and c.takes_user_id
),

policy_callers as (
  select count(*)::int as n from pg_policies
  where coalesce(qual,'')       ~* '\yfn_effective_interface_privileges\y'
     or coalesce(with_check,'') ~* '\yfn_effective_interface_privileges\y'
),

view_callers as (
  select count(*)::int as n from (
    select 1 from pg_views where schemaname not in ('pg_catalog','information_schema')
       and definition ~* '\yfn_effective_interface_privileges\y'
    union all
    select 1 from pg_matviews where schemaname not in ('pg_catalog','information_schema')
       and definition ~* '\yfn_effective_interface_privileges\y'
  ) s
),

-- policies that reach the evaluator THROUGH the wrapper: these are what the wrapper's
-- surviving grant protects
indirect_policies as (
  select count(*)::int as n from pg_policies
  where coalesce(qual,'')       ~* '\yfn_has_interface_privilege_in_org\y'
     or coalesce(with_check,'') ~* '\yfn_has_interface_privilege_in_org\y'
),

checks(seq, check_name, expected, actual) as (

-- ══ A. THE BOUNDARY ══════════════════════════════════════════════════════════
            select  1, 'admin.fn_effective_interface_privileges(bigint,bigint) exists',
                       'yes',
                       case when (select eval_oid from obj) is not null then 'yes' else 'NO' end

-- ⚠️ CHECKS 2-5 ARE THE FIX. The function is SECURITY DEFINER, takes the identity it
--    evaluates as an ARGUMENT, and validates no caller -- so any client role holding
--    EXECUTE can read any user's authorization metadata in any organization through
--    PostgREST. The ACL is the only thing that stops it.
  union all select  2, 'authenticated CANNOT execute the evaluator',
                       'no',
                       case when (select eval_oid from obj) is null then 'n/a'
                            when has_function_privilege('authenticated', (select eval_oid from obj), 'EXECUTE')
                            then 'CAN EXECUTE — the disclosure is open' else 'no' end

  union all select  3, 'anon CANNOT execute the evaluator',
                       'no',
                       case when (select eval_oid from obj) is null then 'n/a'
                            when has_function_privilege('anon', (select eval_oid from obj), 'EXECUTE')
                            then 'CAN EXECUTE' else 'no' end

  union all select  4, 'PUBLIC CANNOT execute the evaluator',
                       'no',
                       case when (select eval_oid from obj) is null then 'n/a'
                            when has_function_privilege('public', (select eval_oid from obj), 'EXECUTE')
                            then 'CAN EXECUTE' else 'no' end

-- ⚠️ service_role IS CHECKED BECAUSE SCHEMA DEFAULTS GRANT IT SILENTLY. The schema
--    admin default function privileges include service_role=EXECUTE, which is how M-A
--    shipped a grant it never wrote. No Edge Function needs this evaluator.
  union all select  5, 'service_role CANNOT execute the evaluator',
                       'no',
                       case when (select eval_oid from obj) is null then 'n/a'
                            when not exists (select 1 from pg_roles where rolname='service_role') then 'n/a — role absent'
                            when has_function_privilege('service_role', (select eval_oid from obj), 'EXECUTE')
                            then 'CAN EXECUTE' else 'no' end

  union all select  6, 'Full evaluator ACL',
                       'reported',
                       coalesce((select e.acl from evaluator e), 'n/a')

-- ══ B. THE WRAPPER MUST STILL WORK ═══════════════════════════════════════════
-- ⚠️ THIS IS THE OTHER HALF OF THE CHANGE AND THE MORE DANGEROUS ONE. Ten RLS policies
--    reach the evaluator through fn_has_interface_privilege_in_org. If its grant had
--    been revoked too, or if it were not SECURITY DEFINER, or if it were owned by a role
--    without EXECUTE on the evaluator, this migration would have taken down the whole
--    authorization surface instead of narrowing it.
  union all select  7, 'authenticated CAN still execute fn_has_interface_privilege_in_org',
                       'yes',
                       case when (select wrap_oid from obj) is null then 'n/a'
                            when has_function_privilege('authenticated', (select wrap_oid from obj), 'EXECUTE') then 'yes'
                            else 'NO — every RLS policy calling it now fails' end

  union all select  8, 'The wrapper is SECURITY DEFINER (its nested call is authorised as the definer)',
                       'yes',
                       coalesce((select case when w.secdef then 'yes' else 'NO — SECURITY INVOKER' end from wrapper w), 'n/a')

  union all select  9, 'The wrapper and the evaluator share an owner',
                       'same owner',
                       coalesce((select case when w.owner = e.owner then 'same owner'
                                             else 'DIFFERENT: wrapper=' || w.owner || ' evaluator=' || e.owner end
                                 from wrapper w, evaluator e), 'n/a')

  union all select 10, 'The wrapper''s owner holds EXECUTE on the evaluator',
                       'yes',
                       coalesce((select case when has_function_privilege(w.owner, (select eval_oid from obj), 'EXECUTE')
                                             then 'yes' else 'NO — the nested call would be denied' end
                                 from wrapper w), 'n/a')

  union all select 11, 'RLS policies reaching the evaluator through the wrapper (protected by check 7)',
                       'reported',
                       (select n::text || ' policies' from indirect_policies)

-- ══ C. THE CALLER GRAPH IS STILL WHAT THE MIGRATION ASSUMED ══════════════════
-- ⚠️ A NEW CONSUMER WOULD SILENTLY BREAK. Anything other than the wrapper that calls
--    the evaluator as a client role now gets permission denied. These checks are how a
--    future regression announces itself instead of appearing as a runtime error.
  union all select 12, 'No RLS policy calls the evaluator DIRECTLY',
                       '0 policies',
                       (select n::text || ' policies' from policy_callers)

  union all select 13, 'No view or materialized view calls the evaluator',
                       '0 views',
                       (select n::text || ' views' from view_callers)

-- ⚠️ THIS REPLACED "only one routine calls the evaluator", WHICH LIVE ARCHITECTURE
--    DISPROVES. Four routines legitimately call it. What must be zero is the number of
--    CLIENT-CALLABLE ones that do not establish whose privileges they may resolve.
  union all select 14, 'No client-callable routine reaches the evaluator with an unvalidated caller-supplied identity',
                       '0 exposed oracles',
                       (select case when n = 0 then '0 exposed oracles'
                                    else n::text || ' EXPOSED: ' || who end
                        from exposed_oracles)

-- ══ D. SEMANTICS UNCHANGED ═══════════════════════════════════════════════════
-- ⚠️ M-C CHANGED NO FUNCTION BODY. These checks prove the evaluator is still the same
--    function it was -- so the FULL_ACCESS expansion, the ALLOW handling and the
--    admin-bypass arm are unchanged by construction rather than by testing.
  union all select 15, 'The evaluator is still SECURITY DEFINER and STABLE',
                       'definer/stable',
                       coalesce((select case when e.secdef and e.volat = 's' then 'definer/stable'
                                             else case when e.secdef then 'definer' else 'INVOKER' end || '/' ||
                                                  case e.volat when 's' then 'stable' when 'i' then 'immutable' else 'VOLATILE' end
                                        end from evaluator e), 'n/a')

  union all select 16, 'Its FULL_ACCESS expansion arm is still present',
                       'present',
                       coalesce((select case when e.src ~* 'FULL_ACCESS' then 'present' else 'ABSENT' end from evaluator e), 'n/a')

  union all select 17, 'Its ALLOW effect filter is still present',
                       'present',
                       coalesce((select case when e.src ~* '''ALLOW''' then 'present' else 'ABSENT' end from evaluator e), 'n/a')

  union all select 18, 'No DENY semantics were introduced',
                       'no DENY',
                       coalesce((select case when e.src ~* '\yDENY\y' then 'DENY PRESENT' else 'no DENY' end from evaluator e), 'n/a')

-- ⚠️ "HIERARCHY-BLIND" IS NOT "NEVER MENTIONS parent_organization_id", AND THE FIRST
--    DRAFT OF THIS CHECK GOT THAT WRONG. It tested for the mere presence of the column
--    and reported FAIL against a correct, unmodified evaluator -- because the live body
--    legitimately contains `o.parent_organization_id is null` TWICE, as the root-ness
--    half of the `organization_code = 'DRUTHION_PLATFORM' and ... is null` provider test.
--    That is an exact-match predicate on one row, not a walk.
--
--    What actually distinguishes layer 1 from layer 2 is TRAVERSAL: a recursive CTE, or
--    a parent reference that is anything other than an IS NULL root test. Both are
--    checked. A check that cries wolf on correct code gets ignored, which is worse than
--    not having it.
  union all select 19, 'It remains exact-match: no hierarchy traversal',
                       'hierarchy-blind',
                       coalesce((select case
                                   when e.src ~* 'with\s+recursive' then 'RECURSIVE CTE PRESENT — layer 1 now walks the hierarchy'
                                   when (length(e.norm) - length(replace(e.norm, 'parent_organization_id', '')))
                                        / length('parent_organization_id')
                                        <> (length(e.norm) - length(replace(e.norm, 'parent_organization_id is null', '')))
                                           / length('parent_organization_id is null')
                                   then 'A parent_organization_id reference is NOT an IS NULL root test — layer 1 may be walking the hierarchy'
                                   else 'hierarchy-blind' end
                                 from evaluator e), 'n/a')

-- ⚠️ CHECK 20 IS THE NON-CIRCULARITY GUARANTEE. If layer 1 ever calls layer 2, the pair
--    becomes mutually recursive inside RLS policies, which are evaluated per row.
  union all select 20, 'Layer 1 does NOT call layer 2 (no reference to fn_authorized_organizations)',
                       'no reference',
                       coalesce((select case when e.src ~* '\yfn_authorized_organizations\y'
                                             then 'CIRCULAR — the evaluator now calls M-B' else 'no reference' end
                                 from evaluator e), 'n/a')

  union all select 21, 'Evaluator definition hash (record and compare across runs)',
                       'unchanged between runs',
                       coalesce((select left(md5(pg_get_functiondef(o.eval_oid)), 12) from obj o where o.eval_oid is not null), 'n/a')

-- ══ E. M-A AND M-B ARE NOT DISTURBED ═════════════════════════════════════════
  union all select 22, 'M-B: authenticated can still execute fn_authorized_organizations',
                       'yes',
                       case when (select mb_oid from obj) is null then 'n/a — M-B not applied'
                            when has_function_privilege('authenticated', (select mb_oid from obj), 'EXECUTE') then 'yes'
                            else 'NO' end

  union all select 23, 'M-B: service_role still cannot execute fn_authorized_organizations',
                       'no',
                       case when (select mb_oid from obj) is null then 'n/a — M-B not applied'
                            when not exists (select 1 from pg_roles where rolname='service_role') then 'n/a — role absent'
                            when has_function_privilege('service_role', (select mb_oid from obj), 'EXECUTE') then 'CAN EXECUTE'
                            else 'no' end

  union all select 24, 'M-A: service_role still has no access to the provider identity objects',
                       'none',
                       case when to_regclass('admin.platform_provider') is null then 'n/a — M-A not applied'
                            when not exists (select 1 from pg_roles where rolname='service_role') then 'n/a — role absent'
                            when has_table_privilege('service_role','admin.platform_provider','SELECT')
                              or has_function_privilege('service_role','admin.fn_provider_organization_id()','EXECUTE')
                            then 'REGRESSED' else 'none' end

-- ⚠️ CHECK 25 GUARDS A SURFACE M-C DELIBERATELY LEFT ALONE. fn_all_active_interfaces_as_grants
--    is the admin-bypass READ side, it IS called by the frontend (two dbRpc sites), and it
--    gates on the caller's own fn_is_confirmed_administrator() server-side. It keeps its
--    grant; a regression here would be M-C over-reaching.
  union all select 25, 'fn_all_active_interfaces_as_grants keeps its authenticated grant (frontend calls it)',
                       'yes',
                       case when (select grants_oid from obj) is null then 'n/a'
                            when has_function_privilege('authenticated', (select grants_oid from obj), 'EXECUTE') then 'yes'
                            else 'NO — two frontend dbRpc call sites would break' end

-- ══ F. TEST THE TEST ═════════════════════════════════════════════════════════
-- ⚠️ CHECKS 2-5 WOULD ALL PASS ON A DATABASE WHERE has_function_privilege ALWAYS
--    ANSWERED false. This proves the mechanism can return the other answer in this
--    session. INFO because it reports a fact rather than judging M-C.
  union all select 26, 'Counterfactual: has_function_privilege CAN return true here',
                       'true — proves checks 2-5 can fail',
                       case when (select wrap_oid from obj) is null then 'n/a'
                            when has_function_privilege('authenticated', (select wrap_oid from obj), 'EXECUTE')
                            then 'true — proves checks 2-5 can fail'
                            else 'false — checks 2-5 are inconclusive in this session' end

-- ══ G. M-C1 — THE SECOND DOOR ════════════════════════════════════════════════
-- ⚠️ fn_impersonation_scope INTERSECTS TWO CALLER-SUPPLIED USERS' PRIVILEGES. A n A = A,
--    so passing the same id twice returned that user's complete set. It reproduced the
--    entire disclosure M-C had just closed, through a different function.
  union all select 28, 'M-C1: authenticated CANNOT execute fn_impersonation_scope',
                       'no',
                       case when to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)') is null then 'n/a — absent'
                            when has_function_privilege('authenticated', 'admin.fn_impersonation_scope(bigint,bigint,bigint)', 'EXECUTE')
                            then 'CAN EXECUTE — the oracle is open' else 'no' end

  union all select 29, 'M-C1: service_role CANNOT execute fn_impersonation_scope',
                       'no',
                       case when to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)') is null then 'n/a — absent'
                            when not exists (select 1 from pg_roles where rolname='service_role') then 'n/a — role absent'
                            when has_function_privilege('service_role', 'admin.fn_impersonation_scope(bigint,bigint,bigint)', 'EXECUTE')
                            then 'CAN EXECUTE' else 'no' end

-- ⚠️ THE PUBLIC SURFACE MUST SURVIVE. fn_start_impersonation_session derives its
--    initiator from auth.uid(), checks the caller's own IMPERSONATION grant, refuses
--    self-impersonation and validates the target. Revoking IT would remove the feature
--    rather than protect it.
  union all select 30, 'fn_start_impersonation_session keeps its authenticated grant (the caller-safe surface)',
                       'yes',
                       case when to_regprocedure('admin.fn_start_impersonation_session(bigint,bigint,text)') is null then 'n/a — absent'
                            when has_function_privilege('authenticated', 'admin.fn_start_impersonation_session(bigint,bigint,text)', 'EXECUTE')
                            then 'yes' else 'NO — impersonation is broken' end

-- ⚠️ fn_is_valid_user_role_assignment IS NOT AN EVALUATOR CALLER, AND MUST KEEP ITS
--    GRANT. The old check 14 flagged it because it names the evaluator in a comment. It
--    is invoked from the WITH CHECK clauses of the user_role INSERT and UPDATE policies,
--    which are evaluated as the querying role -- revoking it would stop user_role writes.
  union all select 31, 'fn_is_valid_user_role_assignment keeps its authenticated grant (user_role policies need it)',
                       'yes',
                       case when to_regprocedure('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)') is null then 'n/a — absent'
                            when has_function_privilege('authenticated', 'admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)', 'EXECUTE')
                            then 'yes' else 'NO — user_role INSERT/UPDATE would fail' end

  union all select 32, 'Routines that actually CALL the evaluator, with client reachability',
                       'reported',
                       coalesce((select string_agg(c.sig || ' [' ||
                                   case when c.client_callable then 'client-callable' else 'internal' end || '/' ||
                                   case when c.derives_caller then 'derives caller' else 'NO CALLER CHECK' end || ']',
                                   '  ' order by c.sig) from evaluator_callers c), '(none)')

  union all select 33, 'Client-callable evaluator callers that also take a user-id parameter (review list)',
                       'reported',
                       (select who from guarded_but_parameterized)

  union all select 27, 'Counterfactual: the evaluator body IS readable (checks 16-20 are not vacuous)',
                       'readable',
                       coalesce((select case when length(e.src) > 800 then 'readable'
                                             else 'SUSPICIOUSLY SHORT (' || length(e.src) || ' chars)' end
                                 from evaluator e), 'n/a')
)

select c.seq,
       case
         when c.seq in (6, 11, 21, 26, 27, 32, 33)     then 'INFO'
         when c.actual is null or c.actual like 'n/a%' then 'INFO'
         when c.seq = 12 then case when c.actual = '0 policies' then 'PASS' else 'FAIL' end
         when c.seq = 13 then case when c.actual = '0 views'    then 'PASS' else 'FAIL' end
         when c.seq = 14 then case when c.actual = '0 exposed oracles' then 'PASS' else 'FAIL' end
         when c.actual = c.expected                    then 'PASS'
         else 'FAIL'
       end                                             as verdict,
       c.check_name                                    as check,
       c.expected,
       c.actual
from checks c
order by c.seq;

rollback;

-- ═══════════════════════════════════════════════════════════════════════════════
-- SECTION 2 — ⚠️⚠️  DISPOSABLE DATABASE ONLY.  NEVER SUPABASE.  ⚠️⚠️
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- ⚠️ COMMENTED OUT, AND IT STAYS THAT WAY. It uses SET ROLE to become `authenticated`
--    and then performs the disclosure. Running it against production would not be a
--    test of the boundary -- before M-C it IS the breach, and after M-C the permission
--    error it produces is already proved by checks 2-5 from the ACL, which is what
--    actually enforces the boundary.
--
-- PREREQUISITE on the disposable instance: auth.uid() replaced with a GUC-backed
-- stand-in, as scripts/probes/mb_behaviour_matrix.sql documents.
--
-- THE EXPLOIT, BEFORE M-C  (measured on a PostgreSQL 17 fixture carrying the live
-- function bodies and the live ACLs)
--
--   set role authenticated;
--   set local test.uid = '<uuid of an ordinary member holding only INVOICES/READ>';
--
--   -- (1) read ANOTHER user's grants by passing their id
--   select ai.interface_code, pr.privilege_code
--   from admin.fn_effective_interface_privileges(<other user id>, <their org>) f
--   join admin.application_interface ai on ai.interface_id = f.interface_id
--   join admin.privilege pr on pr.privilege_id = f.privilege_id;
--   -- RESULT before M-C: ORGANIZATIONS/READ  -- a grant the caller does not hold
--
--   -- (2) enumerate the whole platform with integers. No table SELECT is needed --
--   --     the function itself is the oracle, so RLS on app_user never comes into it.
--   select u, o, count(*)
--   from generate_series(1,7) u cross join generate_series(1,10) o
--   cross join lateral admin.fn_effective_interface_privileges(u, o) f
--   group by u, o having count(*) > 0;
--   -- RESULT before M-C: the complete grant map of every user in every organization,
--   --   including the platform administrator's EIGHT VIRTUAL grants from the
--   --   admin-bypass arm, which are not stored in user_role at all.
--
--   -- RESULT after M-C, for every query above:
--   --   ERROR: permission denied for function fn_effective_interface_privileges
--
-- THE COMPATIBILITY PROOF, which matters as much as the exploit closing
--
--   For each of the seven fixture users, for organization ids 1..10, for two interface
--   codes, call the wrapper as that user and record the boolean:
--
--   set role authenticated; set local test.uid = '<uuid>';
--   select o,
--          admin.fn_has_interface_privilege_in_org(o, array['ORGANIZATIONS'], 'READ'),
--          admin.fn_has_interface_privilege_in_org(o, array['INVOICES'], 'READ')
--   from generate_series(1,10) o;
--
--   ⚠️ THE ORGANIZATION IDS COME FROM generate_series, NOT FROM A SELECT ON
--      admin.organization. The first version of this comparison read the organization
--      list from the table as `authenticated`; RLS is enabled there with no policy
--      granting that role, so it returned zero rows and the before/after diff compared
--      an empty file with an empty file and reported success. It was vacuous, and it
--      looked exactly like a pass. The rewritten form yields 7 true and 133 false
--      values, and those are IDENTICAL before and after M-C.
--
-- ═══════════════════════════════════════════════════════════════════════════════

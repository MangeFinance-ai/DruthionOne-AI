-- ═══════════════════════════════════════════════════════════════════════════════
-- Administration-schema ACL hardening — READ ONLY.
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- Replaces the PART 7 assertions of 20260913190000_harden_druthion_client_acl.sql,
-- which are pinned to `nspname = 'druthion_test'` six times over and have therefore been
-- asserting things about an ever-smaller set since the objects moved to `admin`.
--
-- ⚠️ THE FAILURE THIS PROBE EXISTS TO PREVENT IS NOT "AN ASSERTION FAILED". It is an
--    assertion that quietly stops matching anything and keeps reporting success. A
--    schema-scoped invariant that narrows to the empty set is worse than no invariant,
--    because a green result is indistinguishable from a real pass. So:
--
--      * the schema is resolved, not assumed (check 1), and
--      * checks 2 and 3 make an EMPTY-SET PASS IMPOSSIBLE -- a minimum function count
--        and a set of named anchor signatures that must all be present. Both are pinned
--        to the reviewed live inventory captured for M-D (58 functions in admin,
--        21 of them PUBLIC-executable before M-D): the anchors ARE the M-D manifest
--        plus the seven D2 boundary functions, so the probe cannot pass on a schema that
--        has lost them.
--
--    Delete those two checks and this probe becomes worthless on an empty schema. They
--    are the point, not boilerplate.
--
-- Creates nothing, changes nothing: catalog reads inside BEGIN … ROLLBACK with
-- SET LOCAL TRANSACTION READ ONLY. One result set, for the Supabase SQL Editor.
--
-- Output:  seq | verdict | check | expected | actual
--   PASS decided and correct · FAIL decided and wrong · INFO reports, does not judge
--   ⚠️ INFO IS NOT PASS.
--
-- USAGE
--   Supabase SQL Editor: paste the whole file.
--   psql: psql "$DATABASE_URL" -f supabase/probes/admin_schema_acl_hardening_verify.sql

begin;
set local transaction read only;

with

-- ⚠️ THE SCHEMA IS RESOLVED, NOT HARDCODED IN THE PREDICATES BELOW. 'admin' is the
--    administration schema named by src/lib/db.ts's DOMAIN_SCHEMA registry. Naming it
--    once, here, means a future rename is one edit rather than a silent narrowing.
target as (select 'admin'::text as nsp),

fns as (
  select p.oid, p.proname, p.oid::regprocedure::text as signature,
         p.prosecdef, p.proowner::regrole::text as owner,
         (p.prorettype = 'pg_catalog.trigger'::regtype) as is_trigger,
         coalesce(array_to_string(p.proacl,' '), '(NULL = PUBLIC EXECUTE)') as acl,
         has_function_privilege('public', p.oid, 'EXECUTE') as pub_x,
         (exists (select 1 from pg_roles where rolname='anon')
          and has_function_privilege('anon', p.oid, 'EXECUTE')) as anon_x,
         has_function_privilege('authenticated', p.oid, 'EXECUTE') as auth_x,
         (exists (select 1 from pg_roles where rolname='service_role')
          and has_function_privilege('service_role', p.oid, 'EXECUTE')) as svc_x,
         exists (select 1 from pg_proc q, lateral aclexplode(q.proacl) a
                 where q.oid = p.oid and a.grantee='authenticated'::regrole
                   and a.privilege_type='EXECUTE') as auth_explicit
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace, target t
  where n.nspname = t.nsp and p.prokind = 'f'
),

-- ⚠️ ANCHORS = THE M-D MANIFEST PLUS THE D2 BOUNDARY FUNCTIONS. Every one must exist.
--    If the schema is empty, renamed, or the objects have moved again, checks 2 and 3
--    fail loudly instead of passing vacuously. Listing the manifest here rather than a
--    token sample is deliberate: it is the set whose ACLs M-D is responsible for, so a
--    probe that cannot see all of them cannot speak about M-D at all.
anchors(sig) as (
  values
-- the M-D manifest
         ('admin.fn_caller_organization_id()'),
         ('admin.fn_can_access_organization(bigint)'),
         ('admin.fn_can_create_organization(bigint)'),
         ('admin.fn_can_create_role(bigint,bigint)'),
         ('admin.fn_can_delete_organization(bigint)'),
         ('admin.fn_can_manage_role(bigint,text)'),
         ('admin.fn_can_manage_role_interface_privilege(bigint,text)'),
         ('admin.fn_can_manage_user_organization(bigint,text)'),
         ('admin.fn_can_update_organization(bigint,bigint)'),
         ('admin.fn_can_view_role(bigint)'),
         ('admin.fn_can_view_role_interface_privilege(bigint)'),
         ('admin.fn_cleanup_membership_access()'),
         ('admin.fn_create_role_and_assign(bigint,bigint,text,text,text,jsonb,bigint[])'),
         ('admin.fn_is_valid_role_interface(bigint,bigint)'),
         ('admin.fn_is_valid_user_organization(bigint,bigint)'),
         ('admin.fn_protect_organization_hierarchy()'),
         ('admin.fn_protect_role_scope()'),
         ('admin.fn_protect_user_organization()'),
         ('admin.fn_validate_primary_organization_consistency()'),
         ('admin.fn_validate_role_interface_privilege()'),
         ('admin.fn_validate_user_role_assignment()'),
-- the D2 boundaries (M-A / M-B / M-C / M-C1 and the two evaluators they guard)
         ('admin.fn_effective_interface_privileges(bigint,bigint)'),
         ('admin.fn_impersonation_scope(bigint,bigint,bigint)'),
         ('admin.fn_provider_organization_id()'),
         ('admin.fn_authorized_organizations()'),
         ('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
         ('admin.fn_caller_user_id()'),
         ('admin.fn_is_confirmed_administrator()')
),

-- ⚠️ THE REVIEWED anon EXCEPTION SET, LITERAL. PostgreSQL checks function EXECUTE during
--    RLS policy evaluation and offers no "only from a policy" grant, so a helper called by
--    a policy anon actually evaluates MUST keep anon EXECUTE — which also leaves it
--    directly invokable by anon over PostgREST. Live evidence puts that at exactly
--    3 function(s), each a caller-derived boolean read-authorisation test
--    reached only through SELECT policies. The set is written down, not derived, because
--    every rule anyone has proposed for deriving it over-approximates.
anon_required(sig) as (
  values
         ('admin.fn_can_access_organization(bigint)'),
         ('admin.fn_can_view_role(bigint)'),
         ('admin.fn_can_view_role_interface_privilege(bigint)')
),

-- relations a live policy guards for this function, with per-command anon reachability
anon_dep as (
  select f.oid, f.signature,
         count(*) filter (where
           exists (select 1 from unnest(pol.roles) rn
                    where case when rn = 'public' then true
                               else pg_has_role('anon', rn, 'USAGE') end)
           and has_table_privilege('anon',
                 (quote_ident(pol.schemaname)||'.'||quote_ident(pol.tablename))::regclass,
                 case pol.cmd when 'SELECT' then 'SELECT' when 'INSERT' then 'INSERT'
                              when 'UPDATE' then 'UPDATE' when 'DELETE' then 'DELETE'
                              else 'SELECT, INSERT, UPDATE, DELETE' end)) as live_deps
  from fns f
  join pg_policies pol
    on coalesce(pol.qual,'')||' '||coalesce(pol.with_check,'') ~ ('\m'||f.proname||'\M')
  group by f.oid, f.signature
),

-- the normalized set: every signature M-D is responsible for
normalized(sig) as (
  values
         ('admin.fn_caller_organization_id()'),
         ('admin.fn_can_access_organization(bigint)'),
         ('admin.fn_can_create_organization(bigint)'),
         ('admin.fn_can_create_role(bigint,bigint)'),
         ('admin.fn_can_delete_organization(bigint)'),
         ('admin.fn_can_manage_role(bigint,text)'),
         ('admin.fn_can_manage_role_interface_privilege(bigint,text)'),
         ('admin.fn_can_manage_user_organization(bigint,text)'),
         ('admin.fn_can_update_organization(bigint,bigint)'),
         ('admin.fn_can_view_role(bigint)'),
         ('admin.fn_can_view_role_interface_privilege(bigint)'),
         ('admin.fn_cleanup_membership_access()'),
         ('admin.fn_create_role_and_assign(bigint,bigint,text,text,text,jsonb,bigint[])'),
         ('admin.fn_is_valid_role_interface(bigint,bigint)'),
         ('admin.fn_is_valid_user_organization(bigint,bigint)'),
         ('admin.fn_protect_organization_hierarchy()'),
         ('admin.fn_protect_role_scope()'),
         ('admin.fn_protect_user_organization()'),
         ('admin.fn_validate_primary_organization_consistency()'),
         ('admin.fn_validate_role_interface_privilege()'),
         ('admin.fn_validate_user_role_assignment()')
),

-- functions a LIVE policy names -- the authoritative "must stay authenticated" set
policy_helpers as (
  select distinct f.oid, f.signature, f.auth_x, f.auth_explicit
  from fns f
  where exists (
    select 1 from pg_policies pol
    where coalesce(pol.qual,'')       ~* ('\y' || f.proname || '\s*\(')
       or coalesce(pol.with_check,'') ~* ('\y' || f.proname || '\s*\(')
  )
),

checks(seq, check_name, expected, actual) as (

-- ══ A. THE PROBE IS LOOKING AT SOMETHING ═════════════════════════════════════
            select  1, 'The administration schema exists',
                       'yes',
                       case when exists (select 1 from pg_namespace n, target t where n.nspname = t.nsp)
                            then 'yes' else 'NO — the schema named by this probe is gone or renamed' end

-- ⚠️ CHECKS 2 AND 3 ARE THE EMPTY-SET GUARD. Without them every check below passes on a
--    schema containing no functions — which is exactly how the druthion_test assertions
--    kept reporting success after the objects moved out from under them.
  union all select  2, 'At least 40 functions present (an empty schema must not pass)',
                       'at least 40',
                       (select case when count(*) >= 40 then 'at least 40'
                                    else 'ONLY ' || count(*) || ' — this probe is not looking at the right schema' end
                        from fns)

  union all select  3, 'Every anchor signature resolves',
                       (select count(*)::text || ' of ' || count(*)::text from anchors),
                       (select count(*) filter (where to_regprocedure(a.sig) is not null)::text
                        || ' of ' || count(*)::text
                        || coalesce(', MISSING: ' || string_agg(a.sig, ', ') filter (where to_regprocedure(a.sig) is null), '')
                        from anchors a)

-- ══ B. INVARIANT I1 / I2 — NOTHING IS PUBLIC- OR anon-REACHABLE ══════════════
-- ⚠️ THE ORIGINAL I2, RESTATED FOR THIS SCHEMA. 20260913190000 asserted "no function
--    besides fn_platform_initialized is executable by anon". That function was never
--    moved here (src/lib/db.ts keeps it in UNMOVED_ROUTINES), so for this schema the
--    allowlist is EMPTY and the expected count is zero. No anonymous function is invented.
  union all select  4, 'PUBLIC executes none of the normalized functions',
                       '0',
                       (select count(*)::text
                        || coalesce(': ' || string_agg(f.signature, ', '), '')
                        from fns f join normalized n on n.sig = f.signature where f.pub_x)

  union all select  5, 'No function in the schema at all is executable by PUBLIC',
                       '0',
                       (select count(*)::text
                        || coalesce(': ' || string_agg(f.signature, ', '), '')
                        from fns f where f.pub_x)

-- ══ B2. THE anon EXCEPTION — BOUNDED, NOT ABSENT ═════════════════════════════
-- ⚠️ THIS PROBE DOES NOT ASSERT "anon EXECUTES ZERO admin FUNCTIONS", AND MUST NOT.
--    Exactly 3 reviewed helper(s) keep anon EXECUTE because live SELECT policies
--    anon evaluates call them; asserting zero would fail on a correctly hardened database
--    and invite someone to "fix" it by revoking, which breaks anonymous reads outright.
--    What is asserted instead is that the set is EXACTLY the reviewed one — neither grown
--    (check 6/8) nor still claimed after its justification disappeared (check 7).
  union all select  6, 'anon executes EXACTLY the reviewed exception set',
                       '3 of 3, 0 unexpected',
                       (select (select count(*) from fns f
                                 join anon_required a on a.sig = f.signature where f.anon_x)::text
                               || ' of 3, ' || count(*)::text || ' unexpected'
                               || coalesce(': ' || string_agg(f.signature, ', '), '')
                        from fns f join normalized n on n.sig = f.signature
                        where f.anon_x
                          and not exists (select 1 from anon_required a where a.sig = f.signature))

  union all select  7, 'Every function in the anon-required set still has a live anon-accessible policy dependency',
                       '0 unjustified',
                       (select case when count(*) = 0 then '0 unjustified'
                                    else count(*)::text || ' UNJUSTIFIED: ' || string_agg(a.sig, ', ') end
                        from anon_required a
                        where to_regprocedure(a.sig) is not null
                          and coalesce((select d.live_deps from anon_dep d where d.signature = a.sig), 0) = 0)

  union all select  8, 'No normalized function outside the anon-required set is anon-executable',
                       '0 leaked',
                       (select case when count(*) = 0 then '0 leaked'
                                    else count(*)::text || ' LEAKED: ' || string_agg(f.signature, ', ') end
                        from fns f join normalized n on n.sig = f.signature
                        where f.anon_x
                          and not exists (select 1 from anon_required a where a.sig = f.signature))

  union all select  9, 'Functions holding the anon RLS-compatibility exception',
                       'reported',
                       (select count(*)::text || ' of ' || (select count(*) from normalized)
                        || ' — each is directly invokable by anon; all were reviewed as caller-derived, fail-closed boolean tests'
                        from fns f join anon_required a on a.sig = f.signature where f.anon_x)

-- ══ C. INVARIANT I3 — POLICY HELPERS STILL WORK ══════════════════════════════
-- ⚠️ THE ASSERTION THAT MATTERS MOST, AND THE ONE A NAIVE HARDENING BREAKS. A function
--    named in a live policy that loses authenticated EXECUTE takes down every read and
--    write gated by that policy. Re-derived from pg_policies, never from a list.
  union all select 10, 'Every function named in a live policy is executable by authenticated',
                       '0 broken',
                       (select case when count(*) filter (where not h.auth_x) = 0 then '0 broken'
                                    else count(*) filter (where not h.auth_x)::text || ' BROKEN: '
                                         || string_agg(h.signature, ', ') filter (where not h.auth_x) end
                        from policy_helpers h)

-- ⚠️ "CAN EXECUTE" IS NOT ENOUGH. Before M-D, authenticated could execute these ONLY
--    because PUBLIC could. An implicit grant satisfies check 6 while leaving the
--    function anon-reachable. This check requires the grant to be STATED.
  union all select 11, 'Every policy helper has an EXPLICIT authenticated grant (not via PUBLIC)',
                       '0 implicit',
                       (select case when count(*) filter (where not h.auth_explicit) = 0 then '0 implicit'
                                    else count(*) filter (where not h.auth_explicit)::text || ' IMPLICIT: '
                                         || string_agg(h.signature, ', ') filter (where not h.auth_explicit) end
                        from policy_helpers h)

  union all select 12, 'Functions named in a live policy',
                       'reported',
                       (select count(*)::text || ' functions' from policy_helpers)

-- ══ D. TRIGGER FUNCTIONS ═════════════════════════════════════════════════════
-- ⚠️ A TRIGGER FIRES WITHOUT THE SESSION ROLE HOLDING EXECUTE — verified experimentally
--    on PostgreSQL 17, not assumed: with the trigger function's ACL reduced to
--    {postgres, service_role} and has_function_privilege('authenticated', …) = false,
--    an UPDATE issued as `authenticated` still ran it. So a trigger function needs no
--    client grant, and holding one only makes it an RPC surface.
  union all select 13, 'No trigger function is executable by any client role',
                       '0',
                       (select count(*)::text
                        || coalesce(': ' || string_agg(f.signature, ', ')
                                    filter (where f.is_trigger and (f.pub_x or f.anon_x or f.auth_x)), '')
                        from fns f where f.is_trigger and (f.pub_x or f.anon_x or f.auth_x))

  union all select 14, 'Trigger functions present',
                       'reported',
                       (select count(*)::text || ' trigger function(s)' from fns f where f.is_trigger)

-- ══ E. THE D2 BOUNDARIES ═════════════════════════════════════════════════════
  union all select 15, 'M-C: fn_effective_interface_privileges closed to every client role',
                       'closed',
                       (select case when to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)') is null then 'n/a'
                                    when f.pub_x or f.anon_x or f.auth_x or f.svc_x then 'OPEN: ' || f.acl
                                    else 'closed' end
                        from fns f where f.signature = 'admin.fn_effective_interface_privileges(bigint,bigint)')

  union all select 16, 'M-C1: fn_impersonation_scope closed to every client role',
                       'closed',
                       coalesce((select case when f.pub_x or f.anon_x or f.auth_x or f.svc_x then 'OPEN: ' || f.acl
                                             else 'closed' end
                                 from fns f where f.signature = 'admin.fn_impersonation_scope(bigint,bigint,bigint)'), 'n/a')

  union all select 17, 'M-A: fn_provider_organization_id closed to every client role',
                       'closed',
                       coalesce((select case when f.pub_x or f.anon_x or f.auth_x or f.svc_x then 'OPEN: ' || f.acl
                                             else 'closed' end
                                 from fns f where f.signature = 'admin.fn_provider_organization_id()'), 'n/a')

  union all select 18, 'M-B: fn_authorized_organizations is authenticated-only',
                       'authenticated only',
                       coalesce((select case when f.pub_x or f.anon_x or f.svc_x then 'WIDER: ' || f.acl
                                             when not f.auth_x then 'authenticated CANNOT execute it'
                                             else 'authenticated only' end
                                 from fns f where f.signature = 'admin.fn_authorized_organizations()'), 'n/a')

-- ══ F. SERVICE_ROLE — REPORTED, NOT JUDGED ═══════════════════════════════════
-- ⚠️ DELIBERATELY INFO. Schema admin's default privileges grant service_role EXECUTE on
--    every function created here, so a count above zero is expected and is NOT a finding
--    on its own. Narrowing it reaches D1-owned objects and needs coordination. This
--    number is here so it stays visible rather than becoming invisible background.
  union all select 19, 'Functions service_role can execute (inherited from schema defaults)',
                       'reported',
                       (select count(*)::text || ' of ' || (select count(*) from fns)
                        from fns f where f.svc_x)

  union all select 20, 'Schema default privileges in force (this probe never changes them)',
                       'reported',
                       coalesce((select string_agg(d.defaclobjtype::text || ':' || d.defaclacl::text, '  ')
                                 from pg_default_acl d join pg_namespace n on n.oid = d.defaclnamespace, target t
                                 where n.nspname = t.nsp), '(none)')

-- ══ G. PROVENANCE OF THE ORIGINAL HARDENING ══════════════════════════════════
-- ⚠️ EVIDENCE, NOT PROOF, AND THE DISTINCTION MATTERS. If 20260913190000 ever ran it
--    created druthion_test.acl_restore_point. Absence is consistent with "it never ran"
--    AND with "it ran and the table was later dropped" — a DROP leaves no trace in the
--    catalog. Read this as "no restore-point object exists now", never as "the historical
--    migration never ran".
  union all select 21, 'Restore-point objects present anywhere (evidence, not proof)',
                       'reported',
                       'druthion_test.acl_restore_point = '
                       || coalesce(to_regclass('druthion_test.acl_restore_point')::text, 'NULL')
                       || ' · admin.acl_restore_point = '
                       || coalesce(to_regclass('admin.acl_restore_point')::text, 'NULL')
                       || case when to_regclass('admin.acl_restore_point') is not null
                               then '  ⚠️ M-D creates no persistent object — investigate'
                               else '' end

-- ══ H. TEST THE TEST ═════════════════════════════════════════════════════════
-- ⚠️ CHECKS 4, 5 AND 9 WOULD ALL PASS IF has_function_privilege ALWAYS ANSWERED false.
--    This proves the mechanism can return the other answer here, on this database.
  union all select 22, 'Counterfactual: has_function_privilege CAN return true',
                       'true — proves checks 4, 5 and 13 can fail',
                       (select case when count(*) > 0 then 'true — proves checks 4, 5 and 13 can fail'
                                    else 'false — no function is executable by anyone; checks 4/5/13 are inconclusive' end
                        from fns f where f.auth_x or f.svc_x)
)

select c.seq,
       case
         when c.seq in (9, 12, 14, 19, 20, 21, 22)     then 'INFO'
         when c.actual is null or c.actual like 'n/a%' then 'INFO'
         when c.seq in (4, 5, 13) then case when c.actual = '0' then 'PASS' else 'FAIL' end
         when c.actual = c.expected                    then 'PASS'
         else 'FAIL'
       end                                             as verdict,
       c.check_name                                    as check,
       c.expected,
       c.actual
from checks c
order by c.seq;

rollback;

-- ═══════════════════════════════════════════════════════════════════════════════
-- D2 CLOSEOUT — OBJECT BASELINE CAPTURE  (READ-ONLY)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHY THIS EXISTS
--   Eleven objects carry the Developer 2 organization/application/platform boundary.
--   SIX of them are already hash-pinned by a migration preflight or a probe, so any
--   drift turns a regression run red on its own:
--
--     admin.fn_tenant_root_organization_id(bigint)                 c18594894495
--     admin.fn_create_tenant_organization(text,...,text)           8f7848141f6e
--     admin.fn_protect_organization_hierarchy()                    7bf95f66229e
--     admin.fn_effective_organization_application(bigint,bigint)   24f5040133fb
--     admin.fn_switch_application(bigint)                          e0ede75e048b
--     admin.fn_complete_organization_onboarding(text,...,bigint[]) ddd7e8f5f322
--
--   The other FIVE are the objects D2 CREATED. Nothing pins them, because a
--   migration cannot meaningfully pin the hash of a function it is creating in that
--   same migration — the assertion would be circular. Their probes assert posture,
--   ACL and behaviour instead, which is correct for the slice that introduces them
--   and insufficient as a HANDOFF baseline: after handoff the question stops being
--   "is this correct?" and becomes "has this moved?", and only a recorded hash can
--   answer that.
--
--     admin.fn_provider_organization_id()
--     admin.fn_authorized_organizations()
--     admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)
--     admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)
--     admin.fn_enforce_organization_root_invariant()
--
--   This file records the live baseline for all eleven, in one run, so the next
--   person has a pinnable number for every one of them.
--
-- ⚠️ IT WRITES NOTHING AND ASSERTS NOTHING. No PASS/FAIL column: a capture that
--    grades itself invites someone to "fix" a value to make it green. It reports
--    what the live catalog holds. The values it prints are the baseline; they are
--    transcribed into the next slice's preflight by hand, deliberately.
--
-- ⚠️ THE HASH IS THE PROJECT'S CANONICAL ONE — CRLF collapsed first, then bare CR,
--    then the left 12 of the md5. Any other normalisation produces a different
--    number that will never match a preflight written here.
--
-- ⚠️ EVERY NAME IS RESOLVED THROUGH to_regprocedure(), WHICH RETURNS NULL RATHER
--    THAN RAISING. An object that is absent reports ABSENT on its own row instead
--    of aborting the run and hiding the ten rows that would have been fine.
--
--   \i supabase/probes/d2_closeout_object_baseline_capture.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;
set local transaction read only;

with target(seq, pinned, sig) as (
  values
    -- the five D2-created objects with no recorded hash — the point of this file
    ( 1, 'NOT PINNED — record this', 'admin.fn_provider_organization_id()'),
    ( 2, 'NOT PINNED — record this', 'admin.fn_authorized_organizations()'),
    ( 3, 'NOT PINNED — record this', 'admin.fn_provider_create_organization(text,text,text,bigint,bigint,bigint,text,text,text)'),
    ( 4, 'NOT PINNED — record this', 'admin.fn_create_descendant_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text)'),
    ( 5, 'NOT PINNED — record this', 'admin.fn_enforce_organization_root_invariant()'),
    -- the six already pinned, echoed so one run closes the whole table
    ( 6, 'pinned c18594894495',      'admin.fn_tenant_root_organization_id(bigint)'),
    ( 7, 'pinned 8f7848141f6e',      'admin.fn_create_tenant_organization(text,text,text,bigint,bigint,bigint,text,text,text)'),
    ( 8, 'pinned 7bf95f66229e',      'admin.fn_protect_organization_hierarchy()'),
    ( 9, 'pinned 24f5040133fb',      'admin.fn_effective_organization_application(bigint,bigint)'),
    (10, 'pinned e0ede75e048b',      'admin.fn_switch_application(bigint)'),
    (11, 'pinned ddd7e8f5f322',      'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])')
),
resolved as (
  select t.seq, t.pinned, t.sig, to_regprocedure(t.sig) as oid from target t
)
select
  r.seq,
  r.sig                                                                   as object,
  r.pinned                                                                as recorded_expectation,
  coalesce(left(md5(replace(replace(pg_get_functiondef(r.oid), chr(13) || chr(10), chr(10)),
                            chr(13), chr(10))), 12), 'ABSENT')            as live_hash,
  case when r.oid is null then 'ABSENT'
       else (select case when p.prosecdef then 'SECURITY DEFINER' else 'security invoker' end
                    || ' / ' || case p.provolatile when 'i' then 'IMMUTABLE' when 's' then 'STABLE' else 'VOLATILE' end
                    || ' / owner ' || pg_get_userbyid(p.proowner)
                    || ' / search_path ' || coalesce(array_to_string(p.proconfig, ' '), 'NOT PINNED')
             from pg_proc p where p.oid = r.oid) end                      as posture,
  -- ⚠️ THE CLIENT-ROLE ANSWER IS THE SECURITY-RELEVANT HALF. A structural helper that
  --    becomes reachable by authenticated is a boundary change even with an unchanged body.
  case when r.oid is null then 'ABSENT'
       else coalesce(nullif(concat_ws(', ',
              case when has_function_privilege('public',        r.sig, 'EXECUTE') then 'PUBLIC' end,
              case when to_regrole('anon')          is not null and has_function_privilege('anon',          r.sig, 'EXECUTE') then 'anon' end,
              case when to_regrole('authenticated') is not null and has_function_privilege('authenticated', r.sig, 'EXECUTE') then 'authenticated' end,
              case when to_regrole('service_role')  is not null and has_function_privilege('service_role',  r.sig, 'EXECUTE') then 'service_role' end),
            ''), 'closed to every client role') end                       as client_execute,
  case when r.oid is null then 'ABSENT'
       else (select coalesce(array_to_string(p.proacl, ' '), 'default (no explicit ACL — see the Supabase default-privilege note in 20260927200500)')
             from pg_proc p where p.oid = r.oid) end                       as raw_acl
from resolved r
order by r.seq;

rollback;

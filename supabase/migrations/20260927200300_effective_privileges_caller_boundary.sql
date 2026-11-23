-- Druthion One -- M-C: effective interface privilege caller boundary.
--
-- ============================================================================
-- THE DEFECT
-- ============================================================================
-- admin.fn_effective_interface_privileges(p_user_id bigint, p_organization_id bigint)
-- is SECURITY DEFINER, takes the identity it evaluates AS AN ARGUMENT, validates no
-- caller, and is granted EXECUTE to `authenticated`. Schema admin is PostgREST-exposed
-- (src/lib/db.ts routes every RPC through supabase.schema('admin')), so any signed-in
-- user can call it directly with any arguments.
--
-- Reproduced on a PostgreSQL 17 fixture carrying the live function bodies and the live
-- ACLs, as a real `authenticated` session:
--
--   * a member holding only INVOICES/READ read back another user's ORGANIZATIONS/READ
--     by passing that user's id;
--   * the same member enumerated user ids 1-7 against organization ids 1-10 with
--     generate_series -- no table SELECT required, because the function itself is the
--     oracle -- and recovered the complete grant map of every user in every organization;
--   * including the platform administrator's eight VIRTUAL grants from the admin-bypass
--     arm, which are not stored in user_role at all.
--
-- ⚠️ THIS IS AUTHORIZATION METADATA DISCLOSURE, NOT PRIVILEGE ESCALATION. Reading the
--    map does not grant anything: every write path still checks the caller's own
--    privileges. What it hands an attacker is a precise inventory of who administers
--    what, across every tenant -- the reconnaissance step before a targeted attempt, and
--    a cross-tenant confidentiality breach in its own right.
--
-- ============================================================================
-- THE FIX: REVOKE. NO NEW FUNCTION. NO SIGNATURE CHANGE. NO BODY CHANGE.
-- ============================================================================
-- ⚠️ THIS DEPARTS FROM THE "PARAMETERIZED INTERNAL + CALLER-DERIVED WRAPPER" PATTERN,
--    AND THE CALLER GRAPH IS WHY. The graph was measured before the pattern was chosen:
--
--    LIVE ROUTINES that reference the evaluator ..... exactly ONE
--        admin.fn_has_interface_privilege_in_org(bigint, text[], text)
--        which passes `au.user_id` resolved from auth.uid() -- already caller-derived,
--        already SECURITY DEFINER, already granted to authenticated.
--    LIVE RLS POLICIES that reference it directly ... ZERO
--        (ten policies reach it INDIRECTLY through the wrapper above)
--    FRONTEND RPC CALL SITES ....................... ZERO
--        Every RPC goes through dbRpc() in src/lib/db.ts. Its full inventory is 30
--        routine names and this is not among them. The two files that mention
--        fn_effective_interface_privileges -- grants.service.ts and
--        membership.service.ts -- mention it only in PROSE COMMENTS explaining why they
--        do something else; grants.service.ts reimplements the FULL_ACCESS expansion
--        client-side in expandFullAccessWithMap().
--    EDGE FUNCTIONS ................................ ZERO
--        bootstrap-administrator, provision-app-user, set-temporary-password and
--        signup-user reference neither the evaluator nor the wrapper.
--
--    So the caller-derived wrapper the pattern calls for ALREADY EXISTS and is already
--    the only consumer. Adding a second one would create an API surface with no caller,
--    which is the same mistake as an unnecessary grant. The narrowest contract that
--    closes the defect is to remove the grant that has no caller, and change nothing
--    else. Semantics, signature, body and every internal result stay byte-identical --
--    there is no "before and after" for a legitimate caller to differ across, because
--    the evaluator itself is not touched.
--
--    ⚠️ WHY REVOKING DOES NOT BREAK THE WRAPPER. fn_has_interface_privilege_in_org is
--       SECURITY DEFINER. A function called from inside a SECURITY DEFINER body has its
--       EXECUTE privilege checked against the DEFINER, not the session role. Both
--       functions are owned by the same role, so the nested call keeps working after
--       `authenticated` loses EXECUTE. PART 1 asserts the ownership precondition and
--       PART 3 proves the end-to-end call still succeeds from an actual
--       `SET ROLE authenticated` session.
--
--    If a self-scoped privilege LIST is ever needed by the UI (today nothing asks for
--    one), the follow-up is a single forward migration adding
--        admin.fn_my_effective_interface_privileges(p_organization_id bigint)
--    with no user_id parameter, deriving the user from fn_caller_user_id(), returning
--    zero rows when that is NULL, and restricted to organizations the caller already has
--    an active row in. It is deliberately NOT created here: no consumer exists, and an
--    unused authenticated-facing surface is exactly what this migration is removing.
--
-- ============================================================================
-- NON-CIRCULARITY -- PRESERVED BY DOING NOTHING
-- ============================================================================
-- ⚠️ M-B IS NOT WIRED IN, AND THAT IS THE POINT. Making the evaluator consult
--    admin.fn_authorized_organizations() would close the loop D2-00c identified:
--        fn_authorized_organizations -> fn_has_interface_privilege_in_org
--          -> fn_effective_interface_privileges -> fn_authorized_organizations -> ...
--    unbounded mutual recursion inside functions that RLS policies invoke per row.
--    Layer 1 (exact-match, hierarchy-blind) must never call Layer 2. This migration
--    changes no function body at all, so the layering is preserved by construction --
--    and PART 3 asserts that the evaluator's text still contains no reference to
--    fn_authorized_organizations.
--
-- ============================================================================
-- EXPLICITLY NOT CHANGED
-- ============================================================================
--   * no function body anywhere -- twelve definitions are hash-asserted byte-identical
--   * no RLS policy -- the whole policy surface is hashed and asserted
--   * no role, role_application or role_interface_privilege semantics
--   * FULL_ACCESS expansion, ALLOW semantics -- untouched; no DENY semantics introduced
--   * no organization hierarchy, provider identity or M-B scope semantics
--   * no D1-owned object
--   * ALTER DEFAULT PRIVILEGES is not touched
--
-- Reversible: supabase/rollbacks/20260927200300_effective_privileges_caller_boundary_rollback.sql
-- Verified by: supabase/probes/effective_privileges_caller_boundary_verify.sql

begin;

-- ============================================================================
-- PART 0 -- Baselines.
-- ============================================================================
create temporary table _mc_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash,
       p.proowner::regrole::text        as owner,
       coalesce(array_to_string(p.proacl, ','), '(default)') as acl
from pg_proc p
where p.oid = any (array[
  to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)'),
  to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
  to_regprocedure('admin.fn_all_active_interfaces_as_grants(bigint)'),
  to_regprocedure('admin.fn_authorized_organizations()'),
  to_regprocedure('admin.fn_caller_user_id()'),
  to_regprocedure('admin.fn_user_holds_admin_role(bigint)'),
  to_regprocedure('admin.fn_is_confirmed_administrator()'),
  to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)'),
  to_regprocedure('admin.fn_can_access_organization(bigint)'),
  to_regprocedure('admin.fn_can_create_organization(bigint)'),
  to_regprocedure('admin.fn_can_update_organization(bigint,bigint)'),
  to_regprocedure('admin.fn_can_delete_organization(bigint)'),
  to_regprocedure('admin.fn_platform_root_organization_picker()'),
  to_regprocedure('admin.fn_provider_organization_id()')
]::oid[]);

create temporary table _mc_pre_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                          as policy_hash,
  (select count(*) from pg_policies)                              as policy_count,
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname not in ('pg_catalog','information_schema'))   as routine_count,
  (select md5(coalesce(string_agg(
            c.relname||'|'||c.relrowsecurity||'|'||coalesce(array_to_string(c.relacl,','),'-'),
            E'\n' order by c.relname), ''))
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'admin'
      and c.relname in ('app_user','user_creation_request','user_organization',
                        'user_context','user_role'))              as d1_surface_hash;

-- ============================================================================
-- PART 1 -- Preflight.
--
-- ⚠️ THE CALLER GRAPH IS RE-DERIVED HERE, AT APPLY TIME, NOT TRUSTED FROM THE HEADER.
--    The graph above was measured when this migration was authored. If a new consumer
--    has appeared since -- a policy, a routine, a view -- revoking would break it, so
--    this refuses and names it rather than proceeding on a stale survey.
-- ============================================================================
do $preflight$
declare
  v_eval_oid    oid := to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)');
  v_wrap_oid    oid := to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)');
  v_eval_owner  text;
  v_wrap_owner  text;
  v_row         record;
  v_blockers    text[] := array[]::text[];
begin
  -- 1.1 both functions must exist with their exact live signatures -----------
  if v_eval_oid is null then
    raise exception 'admin.fn_effective_interface_privileges(bigint,bigint) does not exist. Nothing was changed.';
  end if;
  if v_wrap_oid is null then
    raise exception 'admin.fn_has_interface_privilege_in_org(bigint,text[],text) does not exist. It is the ONLY legitimate consumer of the evaluator; without it this migration cannot reason about what revoking breaks. Nothing was changed.';
  end if;
  if (select count(*) from _mc_pre_definitions) <> 14 then
    raise exception 'Expected to baseline 14 existing functions, found %. One is absent or has an unexpected signature; this migration asserts they are unchanged and cannot do so. Nothing was changed.',
      (select count(*) from _mc_pre_definitions);
  end if;

  -- 1.2 the wrapper must be SECURITY DEFINER, owned by the evaluator's owner --
  -- ⚠️ THIS IS THE PRECONDITION THAT MAKES THE REVOKE SAFE. A nested call inside a
  --    SECURITY DEFINER body is authorised against the DEFINER. If the wrapper were
  --    SECURITY INVOKER, or owned by a role without EXECUTE on the evaluator, revoking
  --    `authenticated` would break every policy that reaches the evaluator through it.
  select p.proowner::regrole::text into v_eval_owner from pg_proc p where p.oid = v_eval_oid;
  select p.proowner::regrole::text into v_wrap_owner from pg_proc p where p.oid = v_wrap_oid;

  if not (select p.prosecdef from pg_proc p where p.oid = v_wrap_oid) then
    raise exception 'admin.fn_has_interface_privilege_in_org is NOT SECURITY DEFINER. Revoking authenticated EXECUTE from the evaluator would break every RLS policy that reaches it through this wrapper. Nothing was changed.';
  end if;
  if v_wrap_owner is distinct from v_eval_owner then
    raise exception 'Owner mismatch: the evaluator is owned by % and the wrapper by %. The wrapper''s nested call is authorised against ITS owner, which would not hold EXECUTE after this revoke. Nothing was changed.', v_eval_owner, v_wrap_owner;
  end if;
  if not has_function_privilege(v_wrap_owner, v_eval_oid, 'EXECUTE') then
    raise exception 'The wrapper''s owner (%) does not hold EXECUTE on the evaluator. Nothing was changed.', v_wrap_owner;
  end if;

  -- 1.3 NO RLS policy may reference the evaluator directly -------------------
  for v_row in
    select ('policy ' || policyname || ' on ' || schemaname || '.' || tablename) as description
    from pg_policies
    where coalesce(qual,'')       ~* '\yfn_effective_interface_privileges\y'
       or coalesce(with_check,'') ~* '\yfn_effective_interface_privileges\y'
  loop
    v_blockers := array_append(v_blockers, 'RLS policy calls the evaluator DIRECTLY (a policy is evaluated as the querying role, so this WOULD break): ' || v_row.description);
  end loop;

  -- 1.4 the ONLY routine permitted to reference it is the wrapper ------------
  -- ⚠️ TEXT SCAN, NOT pg_depend. Every routine on this database has a dollar-quoted
  --    body, which PostgreSQL stores as an opaque string and for which it records no
  --    dependency edge at all. A catalog-only check would report a second consumer as
  --    absent.
  for v_row in
    select p.oid::regprocedure::text as description, p.prosecdef, p.proowner::regrole::text as owner
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.oid not in (v_eval_oid, v_wrap_oid)
      and n.nspname not in ('pg_catalog','information_schema')
      and p.prosrc is not null
      and p.prosrc ~* '\yfn_effective_interface_privileges\y'
  loop
    -- A SECURITY DEFINER routine owned by the same role keeps working after the revoke,
    -- so it is reported but not fatal. Anything else is fatal.
    if v_row.prosecdef and v_row.owner = v_eval_owner then
      raise notice 'NOTE: % also calls the evaluator. It is SECURITY DEFINER and owned by %, so it is unaffected by this revoke.', v_row.description, v_row.owner;
    else
      v_blockers := array_append(v_blockers,
        'routine calls the evaluator and would LOSE access (security '
        || case when v_row.prosecdef then 'definer, owner ' || v_row.owner else 'invoker' end
        || '): ' || v_row.description);
    end if;
  end loop;

  -- 1.5 views and materialized views ------------------------------------------
  for v_row in
    select ('view ' || schemaname || '.' || viewname) as description
    from pg_views where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_effective_interface_privileges\y'
    union all
    select ('materialized view ' || schemaname || '.' || matviewname)
    from pg_matviews where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_effective_interface_privileges\y'
  loop
    v_blockers := array_append(v_blockers, 'view definition references the evaluator (evaluated as the querying role): ' || v_row.description);
  end loop;

  if array_length(v_blockers, 1) is not null then
    raise exception E'MIGRATION REFUSED. The caller graph has changed since this migration was authored -- % consumer(s) would lose access:\n  %\n\nRevoking now would break each of the above. Re-derive the caller graph and choose the architecture again. Nothing was changed.',
      array_length(v_blockers, 1), array_to_string(v_blockers, E'\n  ');
  end if;

  -- 1.6 the defect must be present, AND the grant shape must be exactly the one
  --     this migration documents.
  --
  -- ⚠️ THE EXACT SHAPE IS REQUIRED BECAUSE OF THE ROLLBACK. The paired rollback restores
  --    EXECUTE to `authenticated` and `service_role` -- the two roles measured live. It
  --    cannot read this transaction's findings, so its restoration is only exact if what
  --    is removed here is exactly what is documented. A different shape (anon granted,
  --    PUBLIC granted, service_role already absent) means the live ACL is not what this
  --    migration was written against, so it refuses and asks for a human rather than
  --    quietly making the pair asymmetric.
  if not has_function_privilege('authenticated', v_eval_oid, 'EXECUTE') then
    raise exception 'authenticated does NOT hold EXECUTE on admin.fn_effective_interface_privileges(bigint,bigint). The defect this migration closes is not present -- it may already have been closed. Nothing was changed.';
  end if;
  if not (exists (select 1 from pg_roles where rolname='service_role')
          and has_function_privilege('service_role', v_eval_oid, 'EXECUTE')) then
    raise exception 'service_role does NOT hold EXECUTE on the evaluator, but the live ACL this migration was written against does (postgres, authenticated, service_role). The paired rollback would over-restore. Investigate before applying. Nothing was changed.';
  end if;
  if has_function_privilege('anon', v_eval_oid, 'EXECUTE') then
    raise exception 'anon holds EXECUTE on the evaluator, which the live ACL this migration was written against does not. The paired rollback would under-restore. Investigate before applying. Nothing was changed.';
  end if;
  if has_function_privilege('public', v_eval_oid, 'EXECUTE') then
    raise exception 'PUBLIC holds EXECUTE on the evaluator, which the live ACL this migration was written against does not. The paired rollback would under-restore. Investigate before applying. Nothing was changed.';
  end if;

  -- 1.7 the evaluator must not already carry a COMMENT -----------------------
  -- ⚠️ PART 2 SETS ONE, AND A COMMENT CANNOT BE "PUT BACK" BY A ROLLBACK THAT NEVER SAW
  --    IT. If a comment already exists, its text is information this migration would
  --    destroy and the rollback could not restore -- so it refuses instead of
  --    overwriting. The rollback sets the comment back to NULL, which is exact only
  --    because this assertion guarantees NULL was the starting point.
  if obj_description(v_eval_oid, 'pg_proc') is not null then
    raise exception 'admin.fn_effective_interface_privileges already carries a COMMENT (%). PART 2 would overwrite it and the paired rollback could not restore it. Nothing was changed.',
      left(obj_description(v_eval_oid, 'pg_proc'), 80);
  end if;

  -- 1.8 record exactly what is being removed, so the rollback is exact --------
  raise notice 'Preflight passed. Caller graph re-derived at apply time:';
  raise notice '  evaluator owner ................ %', v_eval_owner;
  raise notice '  only routine consumer .......... admin.fn_has_interface_privilege_in_org (SECURITY DEFINER, same owner)';
  raise notice '  policies calling it directly ... 0';
  raise notice '  current evaluator ACL .......... %',
    (select d.acl from _mc_pre_definitions d where d.fn_oid = v_eval_oid);
  raise notice '  EXECUTE held by: authenticated=%  anon=%  PUBLIC=%  service_role=%',
    has_function_privilege('authenticated', v_eval_oid, 'EXECUTE'),
    has_function_privilege('anon', v_eval_oid, 'EXECUTE'),
    has_function_privilege('public', v_eval_oid, 'EXECUTE'),
    case when exists (select 1 from pg_roles where rolname='service_role')
         then has_function_privilege('service_role', v_eval_oid, 'EXECUTE')::text else 'n/a' end;
end $preflight$;

-- ============================================================================
-- PART 2 -- The boundary.
--
-- ⚠️ FOUR REVOKES, ONE OF WHICH IS THE WHOLE FIX AND THREE OF WHICH ARE DEFENCE IN
--    DEPTH. Live holds EXECUTE for `authenticated` and `service_role` only, but PUBLIC
--    and anon are revoked explicitly so that the resulting state is stated rather than
--    inherited -- and so a future re-grant to PUBLIC is a visible diff, not a silent
--    default.
--
-- ⚠️ service_role IS REVOKED, AND IT IS NOT LEFT TO INFERENCE. It holds EXECUTE today.
--    No Edge Function in this repository references the evaluator or the wrapper, and
--    no server path was found that needs it. The schema-level default privileges
--    (postgres / functions in schema admin -> {service_role=EXECUTE}) mean an omitted
--    revoke would look deliberate and be an accident -- the exact shape of the M-A
--    defect. Removing it is stated here, asserted in PART 3, and restored exactly by the
--    paired rollback.
--
-- ⚠️ THE FUNCTION ITSELF IS NOT TOUCHED. No CREATE OR REPLACE, no ALTER, no signature
--    change. Its definition hash must come out identical, which PART 3 asserts -- so
--    every internal result, the FULL_ACCESS expansion and the admin-bypass arm are
--    unchanged by construction, not by testing.
-- ============================================================================
revoke execute on function admin.fn_effective_interface_privileges(bigint, bigint) from authenticated;
revoke execute on function admin.fn_effective_interface_privileges(bigint, bigint) from anon;
revoke execute on function admin.fn_effective_interface_privileges(bigint, bigint) from public;
revoke execute on function admin.fn_effective_interface_privileges(bigint, bigint) from service_role;

comment on function admin.fn_effective_interface_privileges(bigint, bigint) is
  'INTERNAL exact-match privilege evaluator. Layer 1: hierarchy-blind, evaluates (user_id, organization_id) as given and validates no caller -- so it must never be reachable by a client role. No EXECUTE for authenticated, anon, PUBLIC or service_role (M-C, 20260927200300); the only caller is admin.fn_has_interface_privilege_in_org, which is SECURITY DEFINER, owned by the same role, and derives its user from auth.uid(). Layer 1 must never call Layer 2 (admin.fn_authorized_organizations) -- that would be mutually recursive inside RLS policies.';

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_pre         record;
  v_changed     text;
  v_present     int;
  v_eval_oid    oid := to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)');
  v_wrap_oid    oid := to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)');
  v_role        text;
  v_probe_org   bigint;
  v_e2e         text;
begin
  -- 3.1 no client role can reach the evaluator -------------------------------
  foreach v_role in array array['authenticated','anon','public'] loop
    if has_function_privilege(v_role, v_eval_oid, 'EXECUTE') then
      raise exception 'POST-CONDITION FAILED: % can still EXECUTE the evaluator.', v_role;
    end if;
  end loop;
  if exists (select 1 from pg_roles where rolname = 'service_role')
     and has_function_privilege('service_role', v_eval_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role can still EXECUTE the evaluator.';
  end if;

  -- 3.2 the wrapper KEEPS its grant ------------------------------------------
  -- ⚠️ REVOKING THE WRONG FUNCTION WOULD TAKE DOWN EVERY RLS POLICY ON THIS DATABASE.
  --    Ten policies reach the evaluator through this wrapper. Asserting that its grant
  --    survived is the difference between a boundary and an outage.
  if not has_function_privilege('authenticated', v_wrap_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated lost EXECUTE on fn_has_interface_privilege_in_org. Every RLS policy that calls it would now fail.';
  end if;

  -- 3.3 END-TO-END: the wrapper still works from a real authenticated session
  -- ⚠️ A STRUCTURAL ARGUMENT IS NOT A TEST. PART 1 argued that a nested call inside a
  --    SECURITY DEFINER body is authorised against the definer. This EXECUTES that path
  --    as `authenticated` and requires it not to raise 42501. The boolean it returns is
  --    irrelevant here (a migration session has no auth.uid(), so it is false); the only
  --    question is whether permission is denied.
  select o.organization_id into v_probe_org from admin.organization o order by o.organization_id limit 1;
  if v_probe_org is null then
    v_e2e := 'skipped -- no organization rows to probe with';
  else
    begin
      set local role authenticated;
      perform admin.fn_has_interface_privilege_in_org(v_probe_org, array['ORGANIZATIONS'], 'READ');
      reset role;
      v_e2e := 'succeeded as authenticated';
    exception
      when insufficient_privilege then
        reset role;
        -- Two very different causes, and they must not be conflated.
        if has_function_privilege('authenticated', v_wrap_oid, 'EXECUTE') then
          raise exception 'POST-CONDITION FAILED: calling fn_has_interface_privilege_in_org as authenticated raised insufficient_privilege even though authenticated holds EXECUTE on it. The nested call to the evaluator is being denied -- this revoke has broken the wrapper.';
        else
          raise exception 'POST-CONDITION FAILED: authenticated cannot execute the wrapper at all.';
        end if;
      when others then
        reset role;
        raise;
    end;
  end if;

  -- 3.4 the evaluator's DEFINITION is byte-identical -------------------------
  -- ⚠️ THIS IS WHAT MAKES "SEMANTICS UNCHANGED" A FACT RATHER THAN A CLAIM. FULL_ACCESS
  --    expansion, ALLOW handling and the admin-bypass arm cannot have changed, because
  --    the text that implements them did not.
  select count(*) into v_present
  from _mc_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 14 then
    raise exception 'POST-CONDITION FAILED: % of 14 baselined functions still exist by oid.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _mc_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: this migration must change no function definition, but these differ: %', v_changed;
  end if;

  -- 3.5 no OTHER function's grants moved --------------------------------------
  -- ⚠️ A REVOKE AIMED AT ONE FUNCTION SHOULD NOT TOUCH ANOTHER'S ACL. Thirteen of the
  --    fourteen baselined ACLs must be identical; the evaluator's is the one exception.
  select string_agg(h.signature, ', ') into v_changed
  from _mc_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where h.fn_oid <> v_eval_oid
    and coalesce(array_to_string(p.proacl, ','), '(default)') <> h.acl;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: the ACL of these other functions changed: %', v_changed;
  end if;

  -- 3.6 layering preserved -----------------------------------------------------
  if (select p.prosrc from pg_proc p where p.oid = v_eval_oid) ~* '\yfn_authorized_organizations\y' then
    raise exception 'POST-CONDITION FAILED: the evaluator now references fn_authorized_organizations. Layer 1 must never call Layer 2 -- that is mutual recursion inside RLS policies.';
  end if;

  -- 3.7 nothing structural changed ---------------------------------------------
  select * into v_pre from _mc_pre_surface;

  if (select count(*) from pg_policies) <> v_pre.policy_count then
    raise exception 'POST-CONDITION FAILED: the number of RLS policies changed.';
  end if;
  if (select md5(coalesce(string_agg(
                p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
                array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
                E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy definition changed. M-C revokes a grant and nothing else.';
  end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname not in ('pg_catalog','information_schema')) <> v_pre.routine_count then
    raise exception 'POST-CONDITION FAILED: the number of routines changed. M-C creates and drops nothing.';
  end if;
  if (select md5(coalesce(string_agg(
                c.relname||'|'||c.relrowsecurity||'|'||coalesce(array_to_string(c.relacl,','),'-'),
                E'\n' order by c.relname), ''))
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where n.nspname = 'admin'
         and c.relname in ('app_user','user_creation_request','user_organization',
                           'user_context','user_role')) <> v_pre.d1_surface_hash then
    raise exception 'POST-CONDITION FAILED: a Developer 1 object changed.';
  end if;

  -- 3.8 M-A and M-B are intact ---------------------------------------------------
  if has_table_privilege('service_role', 'admin.platform_provider', 'SELECT')
     or has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the M-A ACL correction has been undone.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_authorized_organizations()', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_authorized_organizations()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the M-B grant posture changed.';
  end if;

  raise notice 'M-C complete. admin.fn_effective_interface_privileges(bigint,bigint) is no longer reachable by any client role.';
  raise notice '  end-to-end wrapper check: %', v_e2e;
  raise notice '  the evaluator''s definition is byte-identical -- semantics, FULL_ACCESS expansion and the admin-bypass arm are unchanged by construction.';
  raise notice '  fn_has_interface_privilege_in_org keeps its authenticated grant; the ten policies that reach the evaluator through it are unaffected.';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED.
--
-- ⚠️ REQUIRED HERE, unlike M-A. PostgREST caches which routines are callable. Until it
--    reloads, an `authenticated` request for this RPC is still dispatched from the stale
--    cache and denied only at execution time -- correct, but by a slower path and with a
--    less precise error. Reloading removes it from the cache outright, so the boundary is
--    enforced at the edge as well as in the database.
-- ============================================================================
notify pgrst, 'reload schema';

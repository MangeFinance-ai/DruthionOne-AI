-- Druthion One -- M-C1: impersonation scope caller boundary.
--
-- ============================================================================
-- WHAT M-C MISSED, AND WHY
-- ============================================================================
-- 20260927200300 revoked client EXECUTE on admin.fn_effective_interface_privileges.
-- That boundary holds. But the evaluator has a SECOND authenticated-callable front door:
--
--     admin.fn_impersonation_scope(p_admin_user_id  bigint,
--                                  p_target_user_id bigint,
--                                  p_organization_id bigint)
--
-- SECURITY DEFINER, granted to `authenticated` and `service_role`, and its body is:
--
--     select ... from admin.fn_effective_interface_privileges(p_admin_user_id,  p_organization_id) a
--     join        admin.fn_effective_interface_privileges(p_target_user_id, p_organization_id) t
--       on t.interface_id = a.interface_id and t.privilege_id = a.privilege_id;
--
-- ⚠️ THE INTERSECTION COLLAPSES WHEN BOTH IDS ARE THE SAME. A ∩ A = A. Both ids come
--    from the client, so `fn_impersonation_scope(X, X, org)` returns user X's COMPLETE
--    effective privilege set -- precisely what M-C closed, reachable through a different
--    function. It validates no caller either.
--
-- Reproduced on a PostgreSQL 17 fixture carrying the live bodies and ACLs, as a real
-- `SET ROLE authenticated` session, by a member holding only INVOICES/READ:
--
--     fn_effective_interface_privileges(2,2)  ->  ERROR: permission denied   (M-C holds)
--     fn_impersonation_scope(2,2,2)           ->  [{"interface_id":1,"privilege_id":3}]
--     fn_impersonation_scope(1,1,1)           ->  12 privilege pairs -- the platform
--                                                 administrator's VIRTUAL grants
--     generate_series sweep over (user, org)  ->  the same complete disclosure map M-C
--                                                 closed, recovered in full
--
-- ============================================================================
-- THIS WAS ALREADY KNOWN IN THIS REPOSITORY
-- ============================================================================
-- ⚠️ 20260913190000_harden_druthion_client_acl.sql ALREADY CLASSIFIED THIS FUNCTION,
--    IN THESE WORDS, WITH keep_anon = false AND keep_auth = false:
--
--        'Zero policies. Sole caller is fn_start_impersonation_session, a definer
--         function. ALSO: takes arbitrary user ids and never checks auth.uid(), so a
--         direct client call is a privilege-matrix oracle.'
--
--    That keep-list resolved signatures with `to_regprocedure('admin.' || ...)`.
--    The function now lives in schema `admin`, so the hardening never applied to the
--    copy that is live today, which re-acquired EXECUTE for `authenticated` (and picked
--    up `service_role` from the schema default privileges). M-C1 finishes what that
--    migration started, in the schema where the object actually is.
--
--    The lesson generalises past this one function: a keep-list keyed to a schema name
--    stops protecting anything the moment an object moves schemas, and it fails SILENTLY
--    -- `to_regprocedure` returns NULL and the row is simply skipped.
--
-- ============================================================================
-- THE FIX: REVOKE. NO BODY CHANGE. NO SIGNATURE CHANGE. NO NEW FUNCTION.
-- ============================================================================
-- Caller graph, measured before choosing (repository and live catalog both):
--
--   ROUTINES that CALL it ......... exactly ONE
--       admin.fn_start_impersonation_session(bigint, bigint, text)
--       SECURITY DEFINER, same owner, derives its initiator from auth.uid()
--       (`select user_id ... where auth_user_id = auth.uid() and status = true`),
--       checks the caller's own IMPERSONATION grant, refuses self-impersonation,
--       refuses an inactive target and a target outside the organization -- every one
--       of those checks is bypassed by calling fn_impersonation_scope directly.
--   RLS POLICIES ................... ZERO
--   VIEWS / MATERIALIZED VIEWS ..... ZERO
--   FRONTEND RPC CALL SITES ........ ZERO
--       dbRpc()'s inventory includes fn_start_impersonation_session and
--       fn_end_impersonation_session; fn_impersonation_scope appears nowhere in src/.
--   EDGE FUNCTIONS ................. ZERO
--
-- So `authenticated` EXECUTE has no legitimate caller, and neither does `service_role`.
-- fn_start_impersonation_session remains the public, caller-safe surface and is not
-- touched -- not its grants, not its body, not its semantics.
--
-- ⚠️ WHY REVOKING DOES NOT BREAK IMPERSONATION. fn_start_impersonation_session is
--    SECURITY DEFINER and owned by the same role as fn_impersonation_scope. A nested
--    call inside a SECURITY DEFINER body is authorised against the DEFINER, not the
--    session role -- the same property M-C relied on and proved. PART 1 asserts the
--    ownership precondition; PART 3 proves that calling fn_start_impersonation_session
--    as `authenticated` still enters its body rather than being refused at the door.
--
-- ============================================================================
-- EXPLICITLY NOT CHANGED
-- ============================================================================
--   * no function body anywhere -- definitions are hash-asserted byte-identical
--   * fn_start_impersonation_session: grants, body and semantics untouched
--   * fn_has_any_interface_privilege, fn_has_interface_privilege_in_org,
--     fn_is_valid_user_role_assignment: grants untouched (see the note below)
--   * no RLS policy, no table, no trigger, no D1 object
--   * ALTER DEFAULT PRIVILEGES is not touched
--   * 20260927200300 is NOT edited. It is applied and committed; corrections go forward.
--
-- ⚠️ fn_is_valid_user_role_assignment IS DELIBERATELY LEFT ALONE. M-C's probe reported
--    it as an evaluator caller. It is not one: it MENTIONS
--    fn_effective_interface_privileges in a comment and never executes it. It is also
--    invoked from the WITH CHECK clauses of the user_role INSERT and UPDATE policies,
--    which are evaluated as the querying role -- so `authenticated` MUST retain EXECUTE
--    on it or user_role writes stop working. Revoking it would be an outage, not a fix.
--
-- Reversible: supabase/rollbacks/20260927200400_impersonation_scope_caller_boundary_rollback.sql
-- Verified by: supabase/probes/effective_privileges_caller_boundary_verify.sql (revised)

begin;

-- ============================================================================
-- PART 0 -- Baselines.
-- ============================================================================
create temporary table _mc1_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash,
       p.proowner::regrole::text        as owner,
       coalesce(array_to_string(p.proacl, ','), '(default)') as acl
from pg_proc p
where p.oid = any (array[
  to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)'),
  to_regprocedure('admin.fn_start_impersonation_session(bigint,bigint,text)'),
  to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)'),
  to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)'),
  to_regprocedure('admin.fn_has_any_interface_privilege(text[],text)'),
  to_regprocedure('admin.fn_all_active_interfaces_as_grants(bigint)'),
  to_regprocedure('admin.fn_authorized_organizations()'),
  to_regprocedure('admin.fn_caller_user_id()'),
  to_regprocedure('admin.fn_provider_organization_id()')
]::oid[]);

create temporary table _mc1_pre_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                        as policy_hash,
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname not in ('pg_catalog','information_schema')) as routine_count;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $preflight$
declare
  v_scope_oid   oid := to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)');
  v_start_oid   oid := to_regprocedure('admin.fn_start_impersonation_session(bigint,bigint,text)');
  v_scope_owner text;
  v_start_owner text;
  v_row         record;
  v_blockers    text[] := array[]::text[];
begin
  -- 1.1 both functions must exist with their exact live signatures -----------
  if v_scope_oid is null then
    raise exception 'admin.fn_impersonation_scope(bigint,bigint,bigint) does not exist. Nothing was changed.';
  end if;
  if v_start_oid is null then
    raise exception 'admin.fn_start_impersonation_session(bigint,bigint,text) does not exist. It is the ONLY legitimate caller; without it this migration cannot reason about what revoking breaks. Nothing was changed.';
  end if;
  if (select count(*) from _mc1_pre_definitions) <> 9 then
    raise exception 'Expected to baseline 9 existing functions, found %. One is absent or has an unexpected signature. Nothing was changed.',
      (select count(*) from _mc1_pre_definitions);
  end if;

  -- 1.2 the definer-rights precondition --------------------------------------
  select p.proowner::regrole::text into v_scope_owner from pg_proc p where p.oid = v_scope_oid;
  select p.proowner::regrole::text into v_start_owner from pg_proc p where p.oid = v_start_oid;

  if not (select p.prosecdef from pg_proc p where p.oid = v_start_oid) then
    raise exception 'admin.fn_start_impersonation_session is NOT SECURITY DEFINER. Revoking authenticated EXECUTE from fn_impersonation_scope would break the impersonation flow entirely. Nothing was changed.';
  end if;
  if v_start_owner is distinct from v_scope_owner then
    raise exception 'Owner mismatch: fn_impersonation_scope is owned by % and fn_start_impersonation_session by %. The nested call is authorised against the CALLER function''s owner, which would not hold EXECUTE after this revoke. Nothing was changed.', v_scope_owner, v_start_owner;
  end if;
  if not has_function_privilege(v_start_owner, v_scope_oid, 'EXECUTE') then
    raise exception 'The owner of fn_start_impersonation_session (%) does not hold EXECUTE on fn_impersonation_scope. Nothing was changed.', v_start_owner;
  end if;

  -- 1.3 the caller graph, re-derived at apply time ---------------------------
  -- ⚠️ A REAL CALL, NOT A MENTION. `\yfn_impersonation_scope\s*\(` requires the name to
  --    be followed by an opening parenthesis, which a prose reference is not. The old
  --    M-C probe counted bare name occurrences and reported
  --    fn_is_valid_user_role_assignment -- which only mentions the evaluator in a
  --    comment -- as a caller. A check that cries wolf on correct code gets ignored.
  --
  --    ⚠️ IT IS STILL NOT A PARSER. A call written inside a block comment would match,
  --       and a call built by dynamic SQL would not. It is a conservative screen whose
  --       false positives stop the migration (safe) rather than waving it through.
  for v_row in
    select p.oid::regprocedure::text as description, p.prosecdef, p.proowner::regrole::text as owner
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.oid not in (v_scope_oid, v_start_oid)
      and n.nspname not in ('pg_catalog','information_schema')
      and p.prosrc is not null
      and p.prosrc ~* '\yfn_impersonation_scope\s*\('
  loop
    if v_row.prosecdef and v_row.owner = v_scope_owner then
      raise notice 'NOTE: % also calls fn_impersonation_scope. It is SECURITY DEFINER and owned by %, so it is unaffected by this revoke.', v_row.description, v_row.owner;
    else
      v_blockers := array_append(v_blockers,
        'routine calls fn_impersonation_scope and would LOSE access (security '
        || case when v_row.prosecdef then 'definer, owner ' || v_row.owner else 'invoker' end
        || '): ' || v_row.description);
    end if;
  end loop;

  for v_row in
    select ('policy ' || policyname || ' on ' || schemaname || '.' || tablename) as description
    from pg_policies
    where coalesce(qual,'')       ~* '\yfn_impersonation_scope\s*\('
       or coalesce(with_check,'') ~* '\yfn_impersonation_scope\s*\('
  loop
    v_blockers := array_append(v_blockers, 'RLS policy calls it (policies are evaluated as the querying role, so this WOULD break): ' || v_row.description);
  end loop;

  for v_row in
    select ('view ' || schemaname || '.' || viewname) as description
    from pg_views where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_impersonation_scope\s*\('
    union all
    select ('materialized view ' || schemaname || '.' || matviewname)
    from pg_matviews where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_impersonation_scope\s*\('
  loop
    v_blockers := array_append(v_blockers, 'view calls it: ' || v_row.description);
  end loop;

  if array_length(v_blockers, 1) is not null then
    raise exception E'MIGRATION REFUSED. The caller graph has changed since this migration was authored -- % consumer(s) would lose access:\n  %\n\nRe-derive the caller graph and choose again. Nothing was changed.',
      array_length(v_blockers, 1), array_to_string(v_blockers, E'\n  ');
  end if;

  -- 1.4 the defect must be present, in exactly the documented shape ----------
  -- ⚠️ REQUIRED FOR THE ROLLBACK TO BE EXACT, exactly as in M-C. The paired rollback
  --    restores EXECUTE to `authenticated` and `service_role`. If the live ACL is a
  --    different shape, that restoration would over- or under-restore, so this refuses.
  if not has_function_privilege('authenticated', v_scope_oid, 'EXECUTE') then
    raise exception 'authenticated does NOT hold EXECUTE on fn_impersonation_scope. The defect this migration closes is not present -- it may already have been closed. Nothing was changed.';
  end if;
  if not (exists (select 1 from pg_roles where rolname='service_role')
          and has_function_privilege('service_role', v_scope_oid, 'EXECUTE')) then
    raise exception 'service_role does NOT hold EXECUTE on fn_impersonation_scope, but the live ACL this migration was written against does. The paired rollback would over-restore. Investigate before applying. Nothing was changed.';
  end if;
  if has_function_privilege('anon', v_scope_oid, 'EXECUTE') then
    raise exception 'anon holds EXECUTE on fn_impersonation_scope, which the live ACL this migration was written against does not. Nothing was changed.';
  end if;
  if has_function_privilege('public', v_scope_oid, 'EXECUTE') then
    raise exception 'PUBLIC holds EXECUTE on fn_impersonation_scope, which the live ACL this migration was written against does not. Nothing was changed.';
  end if;

  -- 1.5 the comment must be NULL, so the rollback can restore NULL exactly ---
  if obj_description(v_scope_oid, 'pg_proc') is not null then
    raise exception 'admin.fn_impersonation_scope already carries a COMMENT (%). PART 2 would overwrite it and the paired rollback could not restore it. Nothing was changed.',
      left(obj_description(v_scope_oid, 'pg_proc'), 80);
  end if;

  -- 1.6 M-C must still be in force -------------------------------------------
  -- ⚠️ M-C1 NARROWS THE SECOND DOOR. If the first one is open again, closing this one
  --    would be theatre -- the caller could simply go back to the evaluator directly.
  if has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE') then
    raise exception 'A client role can still execute admin.fn_effective_interface_privileges directly. Migration 20260927200300 is not in force, and closing this second path alone would not close the disclosure. Nothing was changed.';
  end if;

  raise notice 'Preflight passed.';
  raise notice '  fn_impersonation_scope owner ....... %', v_scope_owner;
  raise notice '  only routine caller ................ admin.fn_start_impersonation_session (SECURITY DEFINER, same owner)';
  raise notice '  policies / views calling it ........ 0 / 0';
  raise notice '  current ACL ........................ %',
    (select d.acl from _mc1_pre_definitions d where d.fn_oid = v_scope_oid);
end $preflight$;

-- ============================================================================
-- PART 2 -- The boundary.
--
-- ⚠️ anon AND PUBLIC ARE REVOKED THOUGH NEITHER HOLDS EXECUTE TODAY. The resulting
--    state is then stated rather than inherited, and a future re-grant to PUBLIC shows
--    up as a visible diff instead of a silent default.
-- ============================================================================
revoke execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) from authenticated;
revoke execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) from anon;
revoke execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) from public;
revoke execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) from service_role;

comment on function admin.fn_impersonation_scope(bigint, bigint, bigint) is
  'INTERNAL. Returns the intersection of two users'' effective interface privileges for one organization. Both user ids are parameters and NO caller is validated, so passing the same id twice (A n A = A) returns that user''s complete privilege set -- a privilege-matrix oracle. No EXECUTE for authenticated, anon, PUBLIC or service_role (M-C1, 20260927200400). The only caller is admin.fn_start_impersonation_session, which is SECURITY DEFINER, owned by the same role, derives its initiator from auth.uid(), and checks the caller''s IMPERSONATION grant before reaching here. Never grant this to a client role.';

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_pre        record;
  v_changed    text;
  v_present    int;
  v_role       text;
  v_scope_oid  oid := to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)');
  v_start_oid  oid := to_regprocedure('admin.fn_start_impersonation_session(bigint,bigint,text)');
  v_e2e        text;
begin
  -- 3.1 no client role can reach the helper ----------------------------------
  foreach v_role in array array['authenticated','anon','public'] loop
    if has_function_privilege(v_role, v_scope_oid, 'EXECUTE') then
      raise exception 'POST-CONDITION FAILED: % can still EXECUTE fn_impersonation_scope.', v_role;
    end if;
  end loop;
  if exists (select 1 from pg_roles where rolname='service_role')
     and has_function_privilege('service_role', v_scope_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role can still EXECUTE fn_impersonation_scope.';
  end if;

  -- 3.2 the public surface KEEPS its grant ------------------------------------
  if not has_function_privilege('authenticated', v_start_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated lost EXECUTE on fn_start_impersonation_session. Impersonation is the feature this migration is protecting, not removing.';
  end if;

  -- 3.3 END-TO-END: the public surface still ENTERS ITS BODY as authenticated
  -- ⚠️ NO IMPERSONATION SESSION IS MANUFACTURED. This calls the function with a target
  --    that cannot resolve, from a session with no auth.uid(). The correct outcome is
  --    the function's OWN business exception ("No active app user found for the current
  --    session") -- which proves execution reached the body. An insufficient_privilege
  --    here would mean the revoke hit the wrong door. Nothing is inserted; nothing is
  --    started; the audit table is not written.
  begin
    set local role authenticated;
    begin
      perform admin.fn_start_impersonation_session(-1::bigint, -1::bigint, 'M-C1 preflight probe -- must not reach an insert');
      reset role;
      v_e2e := 'returned without raising (unexpected but not a permission failure)';
    exception
      when insufficient_privilege then
        reset role;
        raise exception 'POST-CONDITION FAILED: calling fn_start_impersonation_session as authenticated raised insufficient_privilege. The revoke has broken the impersonation flow.';
      when others then
        reset role;
        v_e2e := 'entered the body and raised its own check: ' || left(sqlerrm, 60);
    end;
  end;

  -- 3.4 the nested hop is authorised -----------------------------------------
  if not has_function_privilege(
           (select p.proowner::regrole::text from pg_proc p where p.oid = v_start_oid),
           v_scope_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the owner of fn_start_impersonation_session can no longer EXECUTE fn_impersonation_scope.';
  end if;

  -- 3.5 no definition changed --------------------------------------------------
  select count(*) into v_present
  from _mc1_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 9 then
    raise exception 'POST-CONDITION FAILED: % of 9 baselined functions still exist by oid.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _mc1_pre_definitions h join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: this migration must change no function definition, but these differ: %', v_changed;
  end if;

  -- 3.6 no OTHER function's grants moved ---------------------------------------
  select string_agg(h.signature, ', ') into v_changed
  from _mc1_pre_definitions h join pg_proc p on p.oid = h.fn_oid
  where h.fn_oid <> v_scope_oid
    and coalesce(array_to_string(p.proacl, ','), '(default)') <> h.acl;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: the ACL of these other functions changed: %', v_changed;
  end if;

  -- 3.7 M-C is still in force ---------------------------------------------------
  if has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: M-C''s boundary has been undone.';
  end if;

  -- 3.8 M-A and M-B postures are intact -----------------------------------------
  if has_table_privilege('service_role', 'admin.platform_provider', 'SELECT')
     or has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the M-A ACL correction has been undone.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_authorized_organizations()', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_authorized_organizations()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: the M-B grant posture changed.';
  end if;

  -- 3.9 nothing structural changed ------------------------------------------------
  select * into v_pre from _mc1_pre_surface;
  if (select md5(coalesce(string_agg(
                p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
                array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
                E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy definition changed.';
  end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname not in ('pg_catalog','information_schema')) <> v_pre.routine_count then
    raise exception 'POST-CONDITION FAILED: the number of routines changed. This migration creates and drops nothing.';
  end if;

  raise notice 'M-C1 complete. admin.fn_impersonation_scope is no longer reachable by any client role.';
  raise notice '  fn_start_impersonation_session: %', v_e2e;
  raise notice '  Both doors to the privilege evaluator are now closed: the evaluator itself (M-C) and the impersonation-scope helper (M-C1).';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED. The function must leave the callable-routine
-- cache so the boundary is enforced at the edge as well as in the database.
-- ============================================================================
notify pgrst, 'reload schema';

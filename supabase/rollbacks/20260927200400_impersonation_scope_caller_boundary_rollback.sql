-- Rollback for 20260927200400_impersonation_scope_caller_boundary.sql
--
-- ============================================================================
-- WHAT THIS RESTORES
-- ============================================================================
-- The two EXECUTE grants the forward migration removed from
-- admin.fn_impersonation_scope(bigint, bigint, bigint):
--
--     authenticated
--     service_role
--
-- and sets that function's COMMENT back to NULL, which is what it carried before.
--
-- ⚠️ RESTORING THIS RE-OPENS A PRIVILEGE-MATRIX ORACLE. With EXECUTE restored, any
--    signed-in user can call fn_impersonation_scope(X, X, org) through PostgREST and
--    read back user X's complete effective privilege set -- including a platform
--    administrator's virtual grants -- because the function intersects two
--    caller-supplied identities and validates no caller. That is the same disclosure
--    20260927200300 closed on the evaluator itself, reachable through this helper.
--    Roll this back only to return to a known state before re-applying a revised
--    boundary, never as a fix.
--
-- ⚠️ IT DOES NOT TOUCH fn_start_impersonation_session, fn_effective_interface_privileges
--    OR ANY OTHER FUNCTION'S GRANTS. In particular it does NOT undo 20260927200300: the
--    evaluator stays unreachable by client roles. The two migrations roll back
--    independently, and the guard below refuses if M-C's boundary has gone missing,
--    because restoring this one on top of that would be pointless theatre.
--
-- ============================================================================
-- WHY IT CAN RESTORE EXACTLY
-- ============================================================================
-- The forward migration REFUSES unless the pre-state is exactly
-- {owner, authenticated, service_role} with no anon and no PUBLIC, and refuses unless
-- the COMMENT is NULL. Those refusals are what make the two grants and the NULL comment
-- below provably the exact pre-state rather than a guess.
--
-- ⚠️ NO CASCADE. Nothing is dropped here; the word does not appear. GRANT has no CASCADE
--    form and no REVOKE is issued.
--
-- ⚠️ ALTER DEFAULT PRIVILEGES IS NOT TOUCHED.
--
-- Pairs with: supabase/migrations/20260927200400_impersonation_scope_caller_boundary.sql

begin;

-- ============================================================================
-- PART 0 -- Baseline.
-- ============================================================================
create temporary table _mc1_rb_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash,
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

create temporary table _mc1_rb_pre_surface on commit drop as
select
  (select md5(coalesce(string_agg(
            p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
            array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
            E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
     from pg_policies p)                                        as policy_hash,
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname not in ('pg_catalog','information_schema')) as routine_count;

-- ============================================================================
-- PART 1 -- Guard.
-- ============================================================================
do $guard$
declare
  v_scope_oid oid := to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)');
  v_row       record;
  v_blockers  text[] := array[]::text[];
begin
  -- 1.1 the function must exist ----------------------------------------------
  if v_scope_oid is null then
    raise exception 'admin.fn_impersonation_scope(bigint,bigint,bigint) does not exist. Nothing was changed.';
  end if;
  if (select count(*) from _mc1_rb_pre_definitions) <> 9 then
    raise exception 'Expected to baseline 9 existing functions, found %. This rollback asserts they are unchanged and cannot do so. Nothing was changed.',
      (select count(*) from _mc1_rb_pre_definitions);
  end if;

  -- 1.2 the boundary must actually be in effect ------------------------------
  -- ⚠️ REFUSE RATHER THAN NO-OP. If a client role already holds EXECUTE, either M-C1
  --    was never applied or something re-granted it. Granting again would hide which.
  if has_function_privilege('authenticated', v_scope_oid, 'EXECUTE')
     or (exists (select 1 from pg_roles where rolname='service_role')
         and has_function_privilege('service_role', v_scope_oid, 'EXECUTE')) then
    raise exception 'authenticated and/or service_role already holds EXECUTE on fn_impersonation_scope. Migration 20260927200400 is not in effect, or its boundary has already been removed. Nothing was changed.';
  end if;

  -- 1.3 the roles this rollback does NOT restore must still be absent --------
  if has_function_privilege('anon', v_scope_oid, 'EXECUTE') then
    raise exception 'anon holds EXECUTE on fn_impersonation_scope. That is not the state migration 20260927200400 leaves behind. Investigate before rolling back. Nothing was changed.';
  end if;
  if has_function_privilege('public', v_scope_oid, 'EXECUTE') then
    raise exception 'PUBLIC holds EXECUTE on fn_impersonation_scope. That is not the state migration 20260927200400 leaves behind. Investigate before rolling back. Nothing was changed.';
  end if;

  -- 1.4 nothing written since M-C1 may depend on the boundary ----------------
  -- ⚠️ THE DEPENDENCY IS INVERTED AND EASY TO MISS. Nothing "depends on" a revoked grant
  --    in the pg_depend sense, so a catalog scan finds nothing. What can exist is a
  --    LATER object whose safety argument is "only fn_start_impersonation_session can
  --    call this". Restoring the grant silently invalidates that argument. Dollar-quoted
  --    bodies record no dependency edge, so this is a text scan -- and it matches a CALL
  --    (name followed by an opening parenthesis), not a prose mention, because counting
  --    mentions is exactly what made the M-C probe flag a comment as a caller.
  for v_row in
    select p.oid::regprocedure::text as description
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.oid <> v_scope_oid
      and p.oid is distinct from to_regprocedure('admin.fn_start_impersonation_session(bigint,bigint,text)')
      and n.nspname not in ('pg_catalog','information_schema')
      and p.prosrc is not null
      and p.prosrc ~* '\yfn_impersonation_scope\s*\('
  loop
    v_blockers := array_append(v_blockers, 'routine written since M-C1 calls fn_impersonation_scope: ' || v_row.description);
  end loop;

  for v_row in
    select ('policy ' || policyname || ' on ' || schemaname || '.' || tablename) as description
    from pg_policies
    where coalesce(qual,'')       ~* '\yfn_impersonation_scope\s*\('
       or coalesce(with_check,'') ~* '\yfn_impersonation_scope\s*\('
  loop
    v_blockers := array_append(v_blockers, 'policy calls fn_impersonation_scope: ' || v_row.description);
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
    v_blockers := array_append(v_blockers, 'view calls fn_impersonation_scope: ' || v_row.description);
  end loop;

  if array_length(v_blockers, 1) is not null then
    raise exception E'ROLLBACK REFUSED. % object(s) written since M-C1 call fn_impersonation_scope:\n  %\n\nRestoring client EXECUTE would change the security assumptions those objects were written under. Review them first. Nothing was changed.',
      array_length(v_blockers, 1), array_to_string(v_blockers, E'\n  ');
  end if;

  raise notice 'Guard passed: the M-C1 boundary is in effect and nothing new calls fn_impersonation_scope.';
end $guard$;

-- ============================================================================
-- PART 2 -- Restore the exact pre-M-C1 state.
-- ============================================================================
grant execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) to authenticated;
grant execute on function admin.fn_impersonation_scope(bigint, bigint, bigint) to service_role;

comment on function admin.fn_impersonation_scope(bigint, bigint, bigint) is null;

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_pre       record;
  v_changed   text;
  v_present   int;
  v_scope_oid oid := to_regprocedure('admin.fn_impersonation_scope(bigint,bigint,bigint)');
begin
  -- 3.1 the two grants are back ----------------------------------------------
  if not has_function_privilege('authenticated', v_scope_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated does not hold EXECUTE after restoration.';
  end if;
  if exists (select 1 from pg_roles where rolname='service_role')
     and not has_function_privilege('service_role', v_scope_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role does not hold EXECUTE after restoration.';
  end if;

  -- 3.2 and nothing MORE was granted -----------------------------------------
  if has_function_privilege('anon', v_scope_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon holds EXECUTE. This rollback restores authenticated and service_role only.';
  end if;
  if has_function_privilege('public', v_scope_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: PUBLIC holds EXECUTE. This rollback restores authenticated and service_role only.';
  end if;

  -- 3.3 the comment is back to NULL ------------------------------------------
  if obj_description(v_scope_oid, 'pg_proc') is not null then
    raise exception 'POST-CONDITION FAILED: fn_impersonation_scope still carries a COMMENT.';
  end if;

  -- 3.4 M-C is untouched by this rollback --------------------------------------
  -- ⚠️ THE TWO BOUNDARIES ARE INDEPENDENT. Undoing M-C1 must not reopen M-C's door as a
  --    side effect; if it had, this rollback would be quietly doing twice the damage it
  --    claims to.
  if has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_effective_interface_privileges(bigint,bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: a client role can now execute the evaluator directly. This rollback must not undo migration 20260927200300.';
  end if;

  -- 3.5 no definition changed ---------------------------------------------------
  select count(*) into v_present
  from _mc1_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 9 then
    raise exception 'POST-CONDITION FAILED: % of 9 baselined functions still exist by oid.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _mc1_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: these function definitions differ: %', v_changed;
  end if;

  -- 3.6 no OTHER function's ACL moved -------------------------------------------
  select string_agg(h.signature, ', ') into v_changed
  from _mc1_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid
  where h.fn_oid <> v_scope_oid
    and coalesce(array_to_string(p.proacl, ','), '(default)') <> h.acl;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: the ACL of these other functions changed: %', v_changed;
  end if;

  -- 3.7 nothing structural changed -----------------------------------------------
  select * into v_pre from _mc1_rb_pre_surface;
  if (select md5(coalesce(string_agg(
                p.schemaname||'.'||p.tablename||'.'||p.policyname||'|'||p.cmd||'|'||
                array_to_string(p.roles,',')||'|'||coalesce(p.qual,'')||'|'||coalesce(p.with_check,''),
                E'\n' order by p.schemaname, p.tablename, p.policyname), ''))
        from pg_policies p) <> v_pre.policy_hash then
    raise exception 'POST-CONDITION FAILED: an RLS policy definition changed.';
  end if;
  if (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
       where n.nspname not in ('pg_catalog','information_schema')) <> v_pre.routine_count then
    raise exception 'POST-CONDITION FAILED: the number of routines changed. This rollback creates and drops nothing.';
  end if;

  raise warning 'M-C1 rolled back. admin.fn_impersonation_scope is once again EXECUTE-able by authenticated through PostgREST, with two caller-supplied user ids and no caller validation. fn_impersonation_scope(X, X, org) returns user X''s complete effective privilege set.';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED, because the forward migration issued one.
-- ============================================================================
notify pgrst, 'reload schema';

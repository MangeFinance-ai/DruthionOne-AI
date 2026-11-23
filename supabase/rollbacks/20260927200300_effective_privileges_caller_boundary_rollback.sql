-- Rollback for 20260927200300_effective_privileges_caller_boundary.sql
--
-- ============================================================================
-- WHAT THIS RESTORES
-- ============================================================================
-- The two EXECUTE grants the forward migration removed from
-- admin.fn_effective_interface_privileges(bigint, bigint):
--
--     authenticated
--     service_role
--
-- and sets the function's COMMENT back to NULL, which is what it was before.
--
-- ⚠️ RESTORING THIS RE-OPENS A CROSS-TENANT DISCLOSURE. With EXECUTE restored, any
--    signed-in user can call this SECURITY DEFINER function through PostgREST with any
--    p_user_id and any p_organization_id and read back another user's effective
--    authorization metadata -- including a platform administrator's virtual grants.
--    Roll this back only to return to a known state before re-applying a revised
--    boundary, never as a fix.
--
-- ============================================================================
-- WHY IT CAN RESTORE EXACTLY WITHOUT REMEMBERING THE FORWARD RUN
-- ============================================================================
-- ⚠️ IT DOES NOT DERIVE THE GRANT LIST FROM pg_default_acl, AND THAT IS THE DIFFERENCE
--    FROM THE M-A ACL ROLLBACK. There, the privileges had been created by ALTER DEFAULT
--    PRIVILEGES, so the defaults were a live record of what to put back. Here the
--    grants were written by an explicit GRANT in
--    20260926120000_system_administrator_full_access.sql (for authenticated) and by the
--    schema defaults (for service_role) -- a mixture, and pg_default_acl alone would
--    under-restore `authenticated`.
--
--    Instead the forward migration REFUSES unless the pre-state is exactly
--    {postgres, authenticated, service_role} with no anon and no PUBLIC, and refuses
--    unless the COMMENT is NULL. Those refusals are what make the two grants and the
--    NULL comment below provably the exact pre-state, rather than a guess that happens
--    to be right.
--
-- ⚠️ NO CASCADE. Nothing is dropped here; the word does not appear. GRANT has no CASCADE
--    form and no REVOKE is issued against any object.
--
-- ⚠️ ALTER DEFAULT PRIVILEGES IS NOT TOUCHED.
--
-- Pairs with: supabase/migrations/20260927200300_effective_privileges_caller_boundary.sql

begin;

-- ============================================================================
-- PART 0 -- Baseline.
-- ============================================================================
create temporary table _mc_rb_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash,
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

create temporary table _mc_rb_pre_surface on commit drop as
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
  v_eval_oid oid := to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)');
  v_row      record;
  v_blockers text[] := array[]::text[];
begin
  -- 1.1 the function must exist ----------------------------------------------
  if v_eval_oid is null then
    raise exception 'admin.fn_effective_interface_privileges(bigint,bigint) does not exist. Nothing was changed.';
  end if;
  if (select count(*) from _mc_rb_pre_definitions) <> 14 then
    raise exception 'Expected to baseline 14 existing functions, found %. This rollback asserts they are unchanged and cannot do so. Nothing was changed.',
      (select count(*) from _mc_rb_pre_definitions);
  end if;

  -- 1.2 the boundary must actually be in effect ------------------------------
  -- ⚠️ REFUSE RATHER THAN NO-OP. If a client role already holds EXECUTE, either M-C was
  --    never applied or something re-granted it. Granting again would hide which, and
  --    would report success for work it did not do.
  if has_function_privilege('authenticated', v_eval_oid, 'EXECUTE')
     or (exists (select 1 from pg_roles where rolname='service_role')
         and has_function_privilege('service_role', v_eval_oid, 'EXECUTE')) then
    raise exception 'authenticated and/or service_role already holds EXECUTE on the evaluator. Migration 20260927200300 is not in effect, or its boundary has already been removed. Nothing was changed.';
  end if;

  -- 1.3 the roles the forward migration did NOT grant must still be absent ---
  -- ⚠️ THE ROLLBACK RESTORES TWO ROLES, NOT "EVERYTHING". If anon or PUBLIC has acquired
  --    EXECUTE since, this is not the state M-C leaves behind and restoring on top of it
  --    would produce an ACL that never existed.
  if has_function_privilege('anon', v_eval_oid, 'EXECUTE') then
    raise exception 'anon holds EXECUTE on the evaluator. That is not the state migration 20260927200300 leaves behind. Investigate before rolling back. Nothing was changed.';
  end if;
  if has_function_privilege('public', v_eval_oid, 'EXECUTE') then
    raise exception 'PUBLIC holds EXECUTE on the evaluator. That is not the state migration 20260927200300 leaves behind. Investigate before rolling back. Nothing was changed.';
  end if;

  -- 1.4 nothing may have come to depend on the boundary ----------------------
  -- ⚠️ THE DEPENDENCY HERE IS INVERTED, AND IT IS EASY TO MISS. Nothing "depends on" a
  --    revoked grant in the pg_depend sense, so a catalog scan finds nothing. What can
  --    exist is a LATER object written on the assumption that the evaluator is
  --    unreachable by clients -- a policy or routine whose safety argument is "only the
  --    wrapper can call it". Restoring the grant silently invalidates that argument.
  --    Dollar-quoted bodies record no dependency edge, so this is a text scan, per M-A.
  for v_row in
    select p.oid::regprocedure::text as description
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where p.oid <> v_eval_oid
      and p.oid is distinct from to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)')
      and n.nspname not in ('pg_catalog','information_schema')
      and p.prosrc is not null
      and p.prosrc ~* '\yfn_effective_interface_privileges\y'
  loop
    v_blockers := array_append(v_blockers, 'routine written since M-C references the evaluator: ' || v_row.description);
  end loop;

  for v_row in
    select ('policy ' || policyname || ' on ' || schemaname || '.' || tablename) as description
    from pg_policies
    where coalesce(qual,'')       ~* '\yfn_effective_interface_privileges\y'
       or coalesce(with_check,'') ~* '\yfn_effective_interface_privileges\y'
  loop
    v_blockers := array_append(v_blockers, 'policy references the evaluator directly: ' || v_row.description);
  end loop;

  for v_row in
    select ('view ' || schemaname || '.' || viewname) as description
    from pg_views where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_effective_interface_privileges\y'
    union all
    select ('materialized view ' || schemaname || '.' || matviewname)
    from pg_matviews where schemaname not in ('pg_catalog','information_schema')
      and definition ~* '\yfn_effective_interface_privileges\y'
  loop
    v_blockers := array_append(v_blockers, 'view references the evaluator: ' || v_row.description);
  end loop;

  if array_length(v_blockers, 1) is not null then
    raise exception E'ROLLBACK REFUSED. % object(s) written since M-C reference the evaluator:\n  %\n\nRestoring client EXECUTE would change the security assumptions those objects were written under. Review them first. Nothing was changed.',
      array_length(v_blockers, 1), array_to_string(v_blockers, E'\n  ');
  end if;

  raise notice 'Guard passed: the M-C boundary is in effect and nothing new references the evaluator.';
end $guard$;

-- ============================================================================
-- PART 2 -- Restore the exact pre-M-C state.
--
-- ⚠️ TWO ROLES, NAMED EXPLICITLY. Not `GRANT ... TO PUBLIC`, not a derived list: the
--    forward migration refuses unless the pre-state was exactly these two, which is what
--    makes naming them here exact rather than approximate.
-- ============================================================================
grant execute on function admin.fn_effective_interface_privileges(bigint, bigint) to authenticated;
grant execute on function admin.fn_effective_interface_privileges(bigint, bigint) to service_role;

-- The comment M-C added is removed; NULL is what the function carried before.
comment on function admin.fn_effective_interface_privileges(bigint, bigint) is null;

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_pre       record;
  v_changed   text;
  v_present   int;
  v_eval_oid  oid := to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)');
begin
  -- 3.1 the two grants are back ----------------------------------------------
  if not has_function_privilege('authenticated', v_eval_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated does not hold EXECUTE after restoration.';
  end if;
  if exists (select 1 from pg_roles where rolname='service_role')
     and not has_function_privilege('service_role', v_eval_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role does not hold EXECUTE after restoration.';
  end if;

  -- 3.2 and nothing MORE was granted -----------------------------------------
  -- ⚠️ THE HALF OF THE ASSERTION THAT IS EASY TO FORGET. "Everything expected is present"
  --    does not rule out "something unexpected is also present".
  if has_function_privilege('anon', v_eval_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon holds EXECUTE. This rollback restores authenticated and service_role only.';
  end if;
  if has_function_privilege('public', v_eval_oid, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: PUBLIC holds EXECUTE. This rollback restores authenticated and service_role only.';
  end if;

  -- 3.3 the comment is back to NULL ------------------------------------------
  if obj_description(v_eval_oid, 'pg_proc') is not null then
    raise exception 'POST-CONDITION FAILED: the evaluator still carries a COMMENT.';
  end if;

  -- 3.4 no definition changed -------------------------------------------------
  select count(*) into v_present
  from _mc_rb_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 14 then
    raise exception 'POST-CONDITION FAILED: % of 14 baselined functions still exist by oid.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _mc_rb_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: these function definitions differ: %', v_changed;
  end if;

  -- 3.5 no OTHER function's ACL moved ------------------------------------------
  select string_agg(h.signature, ', ') into v_changed
  from _mc_rb_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where h.fn_oid <> v_eval_oid
    and coalesce(array_to_string(p.proacl, ','), '(default)') <> h.acl;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: the ACL of these other functions changed: %', v_changed;
  end if;

  -- 3.6 nothing structural changed ---------------------------------------------
  select * into v_pre from _mc_rb_pre_surface;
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

  raise warning 'M-C rolled back. admin.fn_effective_interface_privileges(bigint,bigint) is once again EXECUTE-able by authenticated through PostgREST, with caller-supplied p_user_id and p_organization_id and no caller validation. Any signed-in user can read any other user''s effective authorization metadata in any organization.';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- ISSUED, because the forward migration issued one.
-- The function becomes callable again; the cache must learn that.
-- ============================================================================
notify pgrst, 'reload schema';

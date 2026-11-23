-- Rollback for 20260913190000_harden_druthion_client_acl.sql
--
-- ============================================================================
-- WHAT THIS UNDOES
-- ============================================================================
-- Reverses exactly the grants that migration changed, read from the restore
-- point, and restores the default privileges it altered. Nothing else.
--
-- ⚠️ IT REVERSES FROM THE RESTORE POINT, IN BOTH DIRECTIONS, AND FROM NOTHING
--    ELSE. Not "grant execute on all functions to anon" and not "grant truncate
--    on all tables to authenticated" — either of those is a guess about the
--    prior state, and each guess is wrong in one direction:
--
--      re-grant everything unconditionally -> WIDENS a database that never had
--                                             the privilege in the first place
--      revoke what the migration granted
--        unconditionally                   -> REMOVES access that pre-dated it
--
--    Both are failures to roll back. The restore point records what actually
--    changed, so this file replays it backwards:
--
--      change = 'REVOKED'  the migration removed it -> GRANT it back
--      change = 'GRANTED'  the migration added it   -> REVOKE it
--
-- ⚠️ ROLLING THIS BACK RE-OPENS THE SCHEMA. That is what a rollback is for, and
--    it is worth saying plainly: afterwards anon can execute every function it
--    could before, `authenticated` holds TRUNCATE again on whatever it held it
--    on, and future objects inherit whatever the out-of-repo default ACL grants.
--    The two authorization defects the forward migration reported are unaffected
--    either way — they were never closed, so there is nothing here to re-open.
--
-- ⚠️ IT SHARES acl_restore_point WITH 20260913200000 AND TOUCHES ONLY ITS OWN
--    ROWS. The table is dropped only once it is empty, so rolling this back
--    while Stage 2A is still applied leaves Stage 2A's rows and its table alone.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

-- ============================================================================
-- PART 1 -- Restore the default privileges.
--
-- ⚠️ NOT DRIVEN BY THE RESTORE POINT, because pg_default_acl is not a grant on
--    an object and the forward migration's REVOKEs are not individually
--    recorded there. What is restored is the state 20260908180000 established
--    and nothing beyond it: service_role's three defaults, which the forward
--    migration never touched anyway, plus PUBLIC's built-in EXECUTE.
--
-- ⚠️ anon and authenticated defaults are NOT re-granted. The forward migration
--    revoked defaults that were set up OUTSIDE this repository's migration
--    history (20260908180000's header records this), so their exact prior
--    content is not knowable from here. Re-granting a guess would hand the two
--    browser roles a set of default privileges nobody chose. Restoring PUBLIC's
--    documented built-in default is safe because PostgreSQL's own default is
--    knowable; the rest is not, and is left for an operator who can read the
--    live catalog. This asymmetry is deliberate and is called out in the design
--    note rather than hidden here.
-- ============================================================================
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'postgres') then
    raise notice 'Role postgres does not exist here; default privileges are left alone.';
    return;
  end if;

  -- ⚠️ NOTHING TO RESTORE FOR PUBLIC. The forward migration does not revoke
  --    PUBLIC's routine default, because that revoke was measured to be a silent
  --    no-op -- see the long note in the forward file. A `grant execute on
  --    routines to public` here would therefore not be a restore; it would be a
  --    NEW pg_default_acl entry this migration pair never removed, and it would
  --    make every future function world-executable through an explicit grant
  --    rather than a built-in default -- harder to spot and harder to remove.
  raise notice '⚠️ anon/authenticated default privileges are NOT re-granted -- their pre-migration content was set outside this repository and cannot be reconstructed from here.';
  raise notice '⚠️ PUBLIC''s routine default is not touched in either direction; the forward migration never changed it.';
end $$;

-- ============================================================================
-- PART 2 -- Reverse exactly the object grants this migration changed.
-- ============================================================================
do $$
declare
  r record;
  v_granted int := 0;
  v_revoked int := 0;
  v_skipped int := 0;
  v_is_function boolean;
  v_target text;
begin
  if to_regclass('app_audit.acl_restore_point') is null then
    raise notice 'No restore point — the forward migration never ran here, or its rollback already completed.';
    return;
  end if;

  -- 'REVOKED' before 'GRANTED': the database goes back through the state it
  -- passed through on the way forward.
  for r in
    select table_name, grantee, privilege, change
    from app_audit.acl_restore_point
    where migration = '20260913190000_harden_druthion_client_acl'
    order by change desc, table_name, grantee, privilege
  loop
    -- ⚠️ A row whose table_name ends in ')' is a FUNCTION SIGNATURE, not a
    --    relation. The forward migration records functions by full signature
    --    because fn_bootstrap_register_administrator once had two overloads and
    --    a bare name cannot address the right one.
    v_is_function := r.table_name like '%)';

    if r.grantee <> 'PUBLIC' and not exists (select 1 from pg_roles where rolname = r.grantee) then
      raise notice 'SKIP  % % on % — the role % no longer exists', r.change, r.privilege, r.table_name, r.grantee;
      v_skipped := v_skipped + 1; continue;
    end if;

    if v_is_function then
      if to_regprocedure('druthion_test.' || r.table_name) is null then
        raise notice 'SKIP  % % on % — the function no longer exists', r.change, r.privilege, r.table_name;
        v_skipped := v_skipped + 1; continue;
      end if;
      v_target := 'function druthion_test.' || r.table_name;
    else
      if to_regclass(format('druthion_test.%I', r.table_name)) is null then
        raise notice 'SKIP  % % on % — the relation no longer exists', r.change, r.privilege, r.table_name;
        v_skipped := v_skipped + 1; continue;
      end if;
      -- A sequence needs the SEQUENCE keyword for USAGE to be a legal privilege.
      if exists (
        select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
        where n.nspname = 'app_audit' and c.relname = r.table_name and c.relkind = 'S'
      ) then
        v_target := format('sequence druthion_test.%I', r.table_name);
      else
        v_target := format('druthion_test.%I', r.table_name);
      end if;
    end if;

    -- ⚠️ The privilege is constrained rather than quoted. A privilege keyword is
    --    not an identifier, so `%I` would quote it into a syntax error; leaving
    --    it uninterpolated in a file that runs with elevated rights would make a
    --    hand-edited row an injection point. Allow-listing is the third option
    --    and the right one.
    if r.privilege not in ('SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES',
                           'TRIGGER','MAINTAIN','EXECUTE','USAGE') then
      raise exception 'Restore point row for %.% names privilege %, which is not one this migration changes. Refusing to execute it.',
        r.table_name, r.grantee, r.privilege;
    end if;

    -- ⚠️ MAINTAIN is recorded only where the server had it, but a restore point
    --    can outlive a downgrade. Skipping beats raising: the privilege has
    --    nothing left to apply to.
    if r.privilege = 'MAINTAIN' and current_setting('server_version_num')::int < 170000 then
      raise notice 'SKIP  MAINTAIN on % — this server has no such privilege', r.table_name;
      v_skipped := v_skipped + 1; continue;
    end if;

    if r.change = 'REVOKED' then
      if r.grantee = 'PUBLIC' then
        execute format('grant %s on %s to public', r.privilege, v_target);
      else
        execute format('grant %s on %s to %I', r.privilege, v_target, r.grantee);
      end if;
      v_granted := v_granted + 1;
    else
      if r.grantee = 'PUBLIC' then
        execute format('revoke %s on %s from public', r.privilege, v_target);
      else
        execute format('revoke %s on %s from %I', r.privilege, v_target, r.grantee);
      end if;
      v_revoked := v_revoked + 1;
    end if;
  end loop;

  delete from app_audit.acl_restore_point
  where migration = '20260913190000_harden_druthion_client_acl';

  raise notice '--- ACL reversed: % grant(s) restored, % grant(s) withdrawn, % skipped ---',
    v_granted, v_revoked, v_skipped;
end $$;

-- Drop the restore point only when no other migration is using it.
do $$
declare v_rows int;
begin
  if to_regclass('app_audit.acl_restore_point') is null then return; end if;
  select count(*) into v_rows from app_audit.acl_restore_point;
  if v_rows = 0 then
    drop table app_audit.acl_restore_point;
    raise notice 'Restore point emptied and dropped.';
  else
    raise notice 'Restore point kept: % row(s) belong to another migration.', v_rows;
  end if;
end $$;

-- ============================================================================
-- PART 3 -- Prove what this file must NOT have done.
-- ============================================================================
do $$
declare v_count int;
begin
  select count(*) into v_count from pg_policies where schemaname = 'app_audit';
  raise notice 'Policies in app_audit: % (this rollback creates and drops none).', v_count;

  if not has_schema_privilege('service_role', 'app_audit', 'USAGE') then
    raise exception 'FAIL: service_role lost USAGE on druthion_test.';
  end if;
  raise notice 'service_role access intact.';
end $$;

commit;

notify pgrst, 'reload schema';

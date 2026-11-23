-- Druthion One -- harden the client-facing ACL on schema druthion_test.
--
-- ============================================================================
-- WHAT THIS IS, AND WHAT IT DELIBERATELY IS NOT
-- ============================================================================
-- This migration changes GRANTS ONLY. It creates no policy, drops no policy,
-- changes no function body, and reads no application row. Every decision below
-- was taken from a function-body audit plus the dependency graph in
-- `claude/acl-hotfix-design.md`, and each is annotated with the evidence.
--
-- ⚠️ IT DOES NOT FIX THE TWO AUTHORIZATION DEFECTS THE AUDIT FOUND.
--    `fn_save_role_grants` / `fn_sync_role_holders` accept a p_role_id owned by
--    another organization, and `fn_save_organization_application` writes a table
--    with no RLS declared anywhere in this repository. Both are FUNCTION BODY
--    and POLICY problems. Bundling them into a grants-only migration would make
--    this file impossible to review as an ACL change and impossible to roll back
--    as one. They get their own migrations. What this file does about them is
--    close the client's reach where that is provably safe, and say loudly where
--    it is not -- see PART 5.
--
-- ============================================================================
-- THE FOUR MEASUREMENTS THIS FILE IS BUILT ON
-- ============================================================================
-- Taken against a real PostgreSQL 16, not reasoned about:
--
--   1. REVOKING FROM `authenticated` ALONE IS INERT WHILE PUBLIC HOLDS EXECUTE.
--      Every role inherits PUBLIC. A revoke that names only `authenticated`
--      reports success and changes nothing. This is why every function revoke
--      below names PUBLIC first.
--
--   2. AN RLS POLICY'S HELPER NEEDS THE *CALLER'S* EXECUTE. `security definer`
--      changes whose rights the BODY runs with, not who may invoke it. A helper
--      named in a policy on a table `authenticated` reads must keep
--      `authenticated` EXECUTE or every read of that table fails.
--      -> the 18 helpers in PART 4's keep-list are keep-listed for this reason.
--
--   3. A NESTED CALL INSIDE A `security definer` FUNCTION DOES *NOT* NEED THE
--      CALLER'S EXECUTE. -> fn_impersonation_scope and fn_role_assignable_in,
--      which appear in zero policies and are only ever called from inside other
--      definer functions, can safely lose it.
--
--   4. FIRING A TRIGGER DOES *NOT* NEED THE CALLER'S EXECUTE on the trigger
--      function. -> fn_auto_provision_admin_for_interface loses it from all
--      three client roles and the trigger keeps working.
--
-- ============================================================================
-- ⚠️ WHY THE REPOSITORY'S EXISTING `revoke ... from public` LINES ARE NOT ENOUGH
-- ============================================================================
-- 20260908180000's own header records that this schema "was originally exposed
-- with USAGE and default privileges granted only to anon/authenticated (set up
-- outside these tracked migrations, before this repo's migration history
-- starts)."
--
-- If that default ACL grants EXECUTE on routines to `anon`, then every function
-- created since is born with an explicit `anon=X` entry -- and
-- `revoke all on function ... from public`, which ~20 migrations dutifully
-- write, DOES NOT REMOVE IT. Revoking PUBLIC removes the PUBLIC entry only.
-- So the schema can be, and by that header probably is, in a state where the
-- migrations look locked down and `anon` executes everything.
--
-- That matters most for the parameterized helpers.
-- `fn_effective_interface_privileges(p_user_id, p_organization_id)` is
-- `security definer` and NEVER REFERENCES auth.uid(). Anyone holding EXECUTE can
-- enumerate any user's privilege matrix in any organization by iterating small
-- integers. The same is true of fn_impersonation_scope.
--
-- PART 1 reports the discovered state instead of assuming it, because the
-- repository cannot see the live ACL and a migration that assumed would be
-- wrong in whichever direction it guessed.
--
-- Schema: druthion_test. Idempotent. Reversible:
--   supabase/rollbacks/20260913190000_harden_druthion_client_acl_rollback.sql
--
-- NOT APPLIED to any live project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- Discover and report. Refuse on anything unrecognised.
-- ============================================================================
do $$
declare
  r record;
  v_any boolean := false;
begin
  if not exists (select 1 from pg_namespace where nspname = 'app_audit') then
    raise exception 'Schema app_audit does not exist. Nothing was changed.';
  end if;

  -- ⚠️ `aclexplode`, not information_schema. That view only shows grants where an
  --    enabled role is grantor or grantee, so it can hide the very entry this
  --    migration exists to remove. The catalog shows everything.
  raise notice '--- DEFAULT PRIVILEGES on app_audit, before ---';
  for r in
    select pg_get_userbyid(d.defaclrole) as grantor,
           case d.defaclobjtype when 'r' then 'tables' when 'S' then 'sequences'
                                when 'f' then 'functions' when 'T' then 'types' else d.defaclobjtype::text end as objtype,
           coalesce(g.rolname, 'PUBLIC') as grantee,
           a.privilege_type
    from pg_default_acl d
    join pg_namespace n on n.oid = d.defaclnamespace
    cross join lateral aclexplode(d.defaclacl) a
    left join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and coalesce(g.rolname, 'PUBLIC') in ('anon', 'authenticated', 'PUBLIC')
    order by 2, 3, 4
  loop
    v_any := true;
    raise notice '  DEFAULT  % % -> % %', r.grantor, rpad(r.objtype, 10), rpad(r.grantee, 14), r.privilege_type;
  end loop;
  if not v_any then
    raise notice '  (no anon/authenticated/PUBLIC default privileges recorded for this schema)';
  end if;

  v_any := false;
  raise notice '--- FUNCTIONS in app_audit executable by anon or PUBLIC, before ---';
  for r in
    select p.proname, coalesce(g.rolname, 'PUBLIC') as grantee
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
    left join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and a.privilege_type = 'EXECUTE'
      and coalesce(g.rolname, 'PUBLIC') in ('anon', 'PUBLIC')
    order by 1, 2
  loop
    v_any := true;
    raise notice '  EXECUTE  % -> %', rpad(r.proname, 46), r.grantee;
  end loop;
  if not v_any then raise notice '  (none)'; end if;

  v_any := false;
  raise notice '--- NON-DATA privileges held by authenticated, before ---';
  for r in
    select c.relname, a.privilege_type
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and g.rolname = 'authenticated'
      and a.privilege_type in ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
    order by 1, 2
  loop
    v_any := true;
    raise notice '  %  % -> authenticated', rpad(r.privilege_type, 11), rpad(r.relname, 34);
  end loop;
  if not v_any then raise notice '  (none)'; end if;

  v_any := false;
  raise notice '--- TABLE privileges held by anon, before ---';
  for r in
    select c.relname, a.privilege_type
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and g.rolname = 'anon' and c.relkind in ('r', 'p', 'v', 'm')
    order by 1, 2
  loop
    v_any := true;
    raise notice '  %  % -> anon', rpad(r.privilege_type, 11), rpad(r.relname, 34);
  end loop;
  if not v_any then raise notice '  (none)'; end if;
end $$;

-- ⚠️ REFUSE rather than proceed if a client role can create objects here. A role
--    with CREATE on the schema can define its own function and re-open every
--    door this file closes, which would make the whole migration theatre.
do $$
declare v_bad text;
begin
  select string_agg(rolname, ', ') into v_bad
  from pg_roles
  where rolname in ('anon', 'authenticated')
    and has_schema_privilege(rolname, 'app_audit', 'CREATE');
  if v_bad is not null then
    raise exception
      'Role(s) % hold CREATE on schema druthion_test. Hardening grants while a client role can '
      'define its own objects here is not a fix. Revoke CREATE deliberately first. Nothing was changed.', v_bad;
  end if;
end $$;

-- ============================================================================
-- PART 2 -- The restore point.
--
-- ⚠️ SHARED WITH 20260913200000, BY DESIGN, AND KEYED BY MIGRATION NAME. Either
--    file may run first: whichever gets there creates the table, the other finds
--    it. Each rollback deletes only its own migration's rows and drops the table
--    only once it is empty.
--
-- ⚠️ BOTH DIRECTIONS ARE RECORDED, and only what actually changed. A privilege
--    already in the desired state is not recorded and is never touched by either
--    direction. This is not symmetry for its own sake -- the asymmetric version
--    of this mechanism corrupted the ACL and a round-trip test caught it:
--    `authenticated` came back holding DELETE but having LOST SELECT, INSERT and
--    UPDATE, grants that pre-dated the migration and it never owned.
--
--      change = 'GRANTED'  absent, this file added it   -> rollback REVOKES it
--      change = 'REVOKED'  present, this file removed it -> rollback GRANTS it
-- ============================================================================
create table if not exists app_audit.acl_restore_point (
  migration      text        not null,
  table_name     text        not null,   -- a relation OR a function identity_arguments key
  grantee        text        not null,
  privilege      text        not null,
  change         text        not null check (change in ('GRANTED', 'REVOKED')),
  recorded_at    timestamptz not null default now(),
  primary key (migration, table_name, grantee, privilege)
);

comment on table app_audit.acl_restore_point is
  'Privileges a named migration actually changed, and in which direction, so its rollback restores the exact prior ACL. Written by the migration, emptied by its rollback. Shared by every migration that changes grants; rows are keyed by migration name.';

-- Functions are recorded under their fully-qualified signature so the rollback
-- can address the exact overload. `fn_bootstrap_register_administrator` had two,
-- which is precisely why the identity has to carry the arguments.
-- ⚠️ KEYED BY OID, NOT BY SIGNATURE STRING. The obvious spelling — match
--    `pg_get_function_identity_arguments` against a hand-written signature —
--    LOOKS right and silently misses: that function emits PARAMETER NAMES
--    ("p_admin_user_id bigint, ..."), so a keep-list written in bare types
--    matches only the zero-argument functions. The first run of the test suite
--    caught exactly that: three of the four functions meant to be closed to
--    `authenticated` stayed open, and the no-argument one closed correctly,
--    which is the failure pattern that makes it look like the mechanism works.
--
--    Resolving each entry through `to_regprocedure` once and comparing OIDs is
--    also robust to a parameter being renamed later, which would silently
--    re-open the function under string matching.
create temporary table tmp_acl_fn (
  signature text primary key,   -- type-only, e.g. fn_impersonation_scope(bigint, bigint, bigint)
  fn_oid    oid,                -- resolved below; null means "not present here"
  keep_anon boolean not null,
  keep_auth boolean not null,
  reason    text    not null
) on commit drop;

-- ============================================================================
-- PART 3 -- DEFAULT PRIVILEGES: deny by default for FUTURE objects.
--
-- ⚠️ CHANGES NOTHING THAT ALREADY EXISTS. `alter default privileges` applies at
--    CREATE time only; PART 4 and PART 5 handle what is already here. The two
--    are genuinely independent and the test proves it.
--
-- ⚠️ `revoke all`, not an enumerated list. Live is PostgreSQL 17 and has the
--    MAINTAIN privilege; this is proved on 16, which does not. `ALL` is correct
--    on both and survives whatever letter PostgreSQL adds next.
--
-- ⚠️ `for role postgres` is named explicitly. Default privileges are keyed by
--    the CREATING role, and application migrations run as postgres. A bare
--    `alter default privileges` would silently key to CURRENT_USER, which is
--    right only by accident.
--
-- After this, every future migration must state the client grants its object
-- needs, AFTER its RLS is defined. That is the same model the eight Stage 2A
-- tables already follow.
-- ============================================================================
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'postgres') then
    raise notice 'Role postgres does not exist here; default privileges are left alone.';
    return;
  end if;

  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute 'alter default privileges for role postgres in schema app_audit revoke all on tables from anon';
    execute 'alter default privileges for role postgres in schema app_audit revoke all on sequences from anon';
    execute 'alter default privileges for role postgres in schema app_audit revoke all on routines from anon';
  end if;

  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute 'alter default privileges for role postgres in schema app_audit revoke all on tables from authenticated';
    execute 'alter default privileges for role postgres in schema app_audit revoke all on sequences from authenticated';
    execute 'alter default privileges for role postgres in schema app_audit revoke all on routines from authenticated';
  end if;

  raise notice 'Default privileges: anon and authenticated now inherit nothing on future tables, sequences or routines.';
  raise notice '  service_role and postgres defaults from 20260908180000 are untouched.';
end $$;

-- ============================================================================
-- ⚠️ THE ONE HOLE THIS MIGRATION CANNOT CLOSE, STATED RATHER THAN PAPERED OVER.
-- ============================================================================
-- PostgreSQL grants EXECUTE on every new function to PUBLIC. The obvious
-- counter is one line:
--
--   alter default privileges for role postgres in schema app_audit
--     revoke execute on routines from public;
--
-- THAT LINE IS A SILENT NO-OP, and it was in this file until the test caught it.
-- Measured four ways on PostgreSQL 16 -- with ROUTINES and with FUNCTIONS, with
-- FOR ROLE postgres and without, on a schema with an existing pg_default_acl row
-- and on one with none:
--
--   * the revoke stores NO pg_default_acl row (0 rows, every time)
--   * the next function created still has proacl = NULL
--   * NULL means "the built-in default", which is {=X/postgres, postgres=X}
--   * so PUBLIC still holds EXECUTE
--
-- ALTER DEFAULT PRIVILEGES accumulates GRANTS on top of the built-in default; it
-- does not subtract from it. A revoke of something only the built-in provides
-- therefore has nothing to record. The grants above DO work -- the anon and
-- authenticated routine defaults really are gone -- because those were explicit
-- pg_default_acl entries to begin with.
--
-- Leaving the line in would have been worse than leaving it out: it reads as if
-- the hole is closed, and measurement 1 says the per-function
-- `revoke ... from authenticated` a future migration might write is INERT while
-- PUBLIC holds EXECUTE. So the requirement is stated where it will be seen
-- instead:
--
--   ⚠️ EVERY MIGRATION THAT CREATES A FUNCTION IN app_audit MUST END WITH
--      `revoke execute on function ... from public;`
--      before granting it to anyone. There is no default that will do it.
--
-- PART 7 asserts the invariant for everything that exists as of this migration,
-- so a future migration that forgets is caught the next time this file's test
-- suite runs rather than in production. An event trigger would enforce it
-- properly, but event triggers need superuser and `postgres` is not one on
-- Supabase, so that is not available here.
-- ============================================================================

-- ============================================================================
-- PART 4 -- EXISTING FUNCTIONS.
--
-- Policy: revoke EXECUTE from PUBLIC and from `anon` on EVERY function in the
-- schema, then grant back only what is proven necessary. Deny-then-allow, so a
-- function nobody thought about ends up closed rather than open.
--
-- ⚠️ `authenticated` is handled by exception, not by sweep. Measurement 2 means
--    a blanket revoke from `authenticated` would break every RLS-gated read in
--    the product. Only the four named below lose it.
-- ============================================================================

-- The keep-list. Every row is a claim with a reason, and PART 7 re-derives the
-- policy dependency from the catalog rather than trusting this list.
insert into tmp_acl_fn (signature, fn_oid, keep_anon, keep_auth, reason)
select v.signature, to_regprocedure('druthion_test.' || v.signature), v.keep_anon, v.keep_auth, v.reason
from (values
  -- ── The one genuine unauthenticated flow in the product ──────────────────
  ('fn_platform_initialized()', true, true,
   'src/App.tsx:162 calls this with NO session, to tell "nobody has installed Druthion yet" from "just not signed in". security definer, returns one boolean, reveals nothing else.'),

  -- ── Trigger-only. Measurement 4: the trigger fires without caller EXECUTE ──
  ('fn_auto_provision_admin_for_interface()', false, false,
   'Invoked only by trg_auto_provision_admin_for_interface on application_interface. Never an RPC.'),

  -- ── Called only from inside other definer functions. Measurement 3 ────────
  ('fn_impersonation_scope(bigint, bigint, bigint)', false, false,
   'Zero policies. Sole caller is fn_start_impersonation_session, a definer function. ALSO: takes arbitrary user ids and never checks auth.uid(), so a direct client call is a privilege-matrix oracle.'),
  ('fn_role_assignable_in(bigint, bigint)', false, false,
   'Zero policies. Sole caller is fn_assign_access, a definer function.'),

  -- ── Withheld pending proof. See PART 5. ──────────────────────────────────
  ('fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)', false, false,
   'security invoker with no admin/interface check, writing organization_application -- a table with no RLS declared in this repository. p_organization_id is caller-supplied and only checked to EXIST.')
) as v(signature, keep_anon, keep_auth, reason);

-- ⚠️ REFUSE on a keep-list entry that resolves to nothing. An unresolved row is
--    almost always a signature typo, and a typo here fails OPEN in one direction
--    (a function meant to be closed stays open) or CLOSED in the other (the one
--    anon flow in the product breaks). Neither should be discovered in
--    production, and both are silent without this check.
do $$
declare v_missing text;
begin
  select string_agg(signature, ', ') into v_missing from tmp_acl_fn where fn_oid is null;
  if v_missing is not null then
    raise exception
      'These keep-list signatures resolve to no function in app_audit: %. '
      'Either the function was renamed or the signature is wrong -- both would make this '
      'migration silently do the wrong thing. Nothing was changed.', v_missing;
  end if;
end $$;

do $$
declare
  r record;
  v_sig text;
  v_keep_anon boolean;
  v_keep_auth boolean;
  v_revoked int := 0;
  v_auth_revoked int := 0;
begin
  for r in
    -- ⚠️ oidvectortypes, NOT pg_get_function_identity_arguments. The latter emits
    --    PARAMETER NAMES ("p_user_id bigint, ..."), and `to_regprocedure` — which
    --    the ROLLBACK uses to find this function again — REJECTS those outright
    --    with `invalid type name "p_user_id bigint"`. Storing that form produced a
    --    restore point the rollback could not read: it failed on the first
    --    function row and restored nothing. Type-only is the form both
    --    to_regprocedure and GRANT/REVOKE accept.
    select p.oid,
           p.proname || '(' || pg_catalog.oidvectortypes(p.proargtypes) || ')' as signature,
           p.proname
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'app_audit' and p.prokind = 'f'
    order by 2
  loop
    v_sig := r.signature;
    -- Matched on OID, never on the signature text. See the tmp_acl_fn comment.
    select f.keep_anon, f.keep_auth into v_keep_anon, v_keep_auth
    from tmp_acl_fn f where f.fn_oid = r.oid;
    v_keep_anon := coalesce(v_keep_anon, false);
    v_keep_auth := coalesce(v_keep_auth, true);   -- default: keep, per measurement 2

    -- PUBLIC. Recorded only when it actually held EXECUTE, so the rollback does
    -- not hand PUBLIC a privilege it never had.
    if has_function_privilege('public', r.oid, 'EXECUTE') then
      insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
      values ('20260913190000_harden_druthion_client_acl', v_sig, 'PUBLIC', 'EXECUTE', 'REVOKED')
      on conflict do nothing;
      execute format('revoke execute on function druthion_test.%s from public', v_sig);
      v_revoked := v_revoked + 1;
    end if;

    -- anon.
    if not v_keep_anon and exists (select 1 from pg_roles where rolname = 'anon') then
      -- ⚠️ Re-checked AFTER the PUBLIC revoke above. has_function_privilege is
      --    true for anon whenever PUBLIC holds EXECUTE, so checking first would
      --    record a phantom anon grant that never existed in its own right.
      if has_function_privilege('anon', r.oid, 'EXECUTE') then
        insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
        values ('20260913190000_harden_druthion_client_acl', v_sig, 'anon', 'EXECUTE', 'REVOKED')
        on conflict do nothing;
        execute format('revoke execute on function druthion_test.%s from anon', v_sig);
        v_revoked := v_revoked + 1;
      end if;
    end if;

    -- authenticated, by exception only.
    if not v_keep_auth and exists (select 1 from pg_roles where rolname = 'authenticated') then
      if has_function_privilege('authenticated', r.oid, 'EXECUTE') then
        insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
        values ('20260913190000_harden_druthion_client_acl', v_sig, 'authenticated', 'EXECUTE', 'REVOKED')
        on conflict do nothing;
        execute format('revoke execute on function druthion_test.%s from authenticated', v_sig);
        v_auth_revoked := v_auth_revoked + 1;
        raise notice 'CLOSED to authenticated: %', v_sig;
      end if;
    end if;
  end loop;

  raise notice '--- Functions: % PUBLIC/anon EXECUTE grant(s) revoked, % authenticated grant(s) revoked ---',
    v_revoked, v_auth_revoked;
end $$;

-- ⚠️ Granted back EXPLICITLY, after the sweep, so the one anon-executable
--    function in the schema is a visible line rather than an absence.
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'anon')
     and to_regprocedure('admin.fn_platform_initialized()') is not null then
    if not has_function_privilege('anon', 'admin.fn_platform_initialized()', 'EXECUTE') then
      insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
      values ('20260913190000_harden_druthion_client_acl', 'fn_platform_initialized()', 'anon', 'EXECUTE', 'GRANTED')
      on conflict do nothing;
    end if;
    grant execute on function admin.fn_platform_initialized() to anon;
    raise notice 'anon retains EXECUTE on fn_platform_initialized() only -- the pre-authentication bootstrap check.';
  end if;
end $$;

-- ============================================================================
-- PART 5 -- ⚠️ WHAT THIS FILE REFUSES TO CALL FIXED.
-- ============================================================================
do $$
begin
  raise notice '';
  raise notice '=== TWO AUTHORIZATION DEFECTS REMAIN OPEN. THEY ARE NOT ACL PROBLEMS. ===';
  raise notice '';
  raise notice '1. fn_save_role_grants / fn_sync_role_holders accept a p_role_id owned by';
  raise notice '   ANOTHER organization. Both authority checks are organization-blind:';
  raise notice '   fn_is_confirmed_administrator() names no organization at all, and';
  raise notice '   fn_has_any_interface_privilege() ORs across every organization the caller';
  raise notice '   holds. Demonstrated end to end: an administrator of org 1 granted, and';
  raise notice '   then stripped, an org 2 user''s access by passing org 2''s role_id.';
  raise notice '   fn_role_assignable_in(p_role_id, caller_org) -- which already exists and';
  raise notice '   which fn_assign_access already calls -- returns FALSE for that call and is';
  raise notice '   simply not consulted. Fixing it means editing the function bodies.';
  raise notice '   EXECUTE is NOT revoked here: it would break the Role Permissions screen';
  raise notice '   for legitimate administrators without closing the hole for anyone who';
  raise notice '   reaches the RPC another way.';
  raise notice '';
  raise notice '2. fn_save_organization_application is security invoker with no';
  raise notice '   admin/interface check, so RLS on organization_application IS its only';
  raise notice '   authorization -- and no migration in this repository enables RLS on that';
  raise notice '   table or creates a policy for it. authenticated EXECUTE is REVOKED above,';
  raise notice '   which disables the Organization Applications admin screen. Restore it by';
  raise notice '   proving the RLS, not by re-granting.';
  raise notice '';
end $$;

-- ============================================================================
-- PART 6 -- EXISTING TABLES.
--
-- ⚠️ SELECT / INSERT / UPDATE / DELETE FOR `authenticated` ARE NOT TOUCHED.
--    RLS-backed application behaviour depends on them, table by table, and this
--    file has no way to know which. Removing them blindly would break the
--    product while looking like security work. The ONLY exception is the eight
--    Stage 2A transaction tables in PART 6b.
--
-- What goes: privileges no browser client has any use for.
--   TRUNCATE   -- ⚠️ RLS DOES NOT GATE IT. A row-level policy cannot stop
--                  `truncate`; the table privilege is the only thing that does.
--                  This is the one that actually matters.
--   REFERENCES -- lets a role point a foreign key at the table.
--   TRIGGER    -- lets a role attach a trigger. Harmless only because neither
--                  client role holds CREATE on the schema, which PART 1 refuses
--                  to proceed without.
--   MAINTAIN   -- PostgreSQL 17+. VACUUM/ANALYZE/REINDEX/CLUSTER/REFRESH.
-- ============================================================================
do $$
declare
  r record;
  v_privs text[];
  v_priv text;
  v_removed int := 0;
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise notice 'Role authenticated does not exist here; nothing to tighten.';
    return;
  end if;

  -- ⚠️ Built from the SERVER's own catalog rather than hardcoded. MAINTAIN does
  --    not exist before 17, and naming it there is a syntax error -- which would
  --    make this file apply on live and fail on every 16 test rig, or the
  --    reverse. Asking the server which privileges it has is the only spelling
  --    that is correct on both.
  select array_agg(p) into v_privs
  from unnest(array['TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN']) as p
  where p <> 'MAINTAIN' or current_setting('server_version_num')::int >= 170000;

  for r in
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'app_audit' and c.relkind in ('r', 'p')
    order by 1
  loop
    foreach v_priv in array v_privs loop
      -- Direct grant only: has_table_privilege would also be true via PUBLIC,
      -- and revoking `authenticated` would not remove a PUBLIC grant anyway.
      if exists (
        select 1 from pg_class c
        join pg_namespace n on n.oid = c.relnamespace
        cross join lateral aclexplode(c.relacl) a
        join pg_roles g on g.oid = a.grantee
        where n.nspname = 'app_audit' and c.relname = r.relname
          and g.rolname = 'authenticated' and a.privilege_type = v_priv
      ) then
        insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
        values ('20260913190000_harden_druthion_client_acl', r.relname, 'authenticated', v_priv, 'REVOKED')
        on conflict do nothing;
        execute format('revoke %s on druthion_test.%I from authenticated', v_priv, r.relname);
        v_removed := v_removed + 1;
      end if;
    end loop;
  end loop;

  raise notice '--- Tables: % non-data privilege(s) removed from authenticated. SELECT/INSERT/UPDATE/DELETE untouched. ---', v_removed;
end $$;

-- anon has no proven table dependency anywhere in this product: the only
-- pre-authentication call is fn_platform_initialized(), which is
-- `security definer` and therefore reads its tables as the definer, not as anon.
-- 20260908210000 already did this for app_user alone; this generalises it.
do $$
declare r record; v_removed int := 0;
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then return; end if;

  for r in
    select c.relname, a.privilege_type
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and g.rolname = 'anon' and c.relkind in ('r', 'p')
    order by 1, 2
  loop
    insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
    values ('20260913190000_harden_druthion_client_acl', r.relname, 'anon', r.privilege_type, 'REVOKED')
    on conflict do nothing;
    execute format('revoke %s on druthion_test.%I from anon', r.privilege_type, r.relname);
    v_removed := v_removed + 1;
  end loop;

  -- ⚠️ Sequences too. A sequence privilege is not a table privilege and survives
  --    a table-only sweep; anon holding USAGE on a bigserial's sequence lets it
  --    burn ids even with no table access.
  for r in
    select c.relname, a.privilege_type
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and g.rolname = 'anon' and c.relkind = 'S'
    order by 1, 2
  loop
    insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
    values ('20260913190000_harden_druthion_client_acl', r.relname, 'anon', r.privilege_type, 'REVOKED')
    on conflict do nothing;
    execute format('revoke %s on sequence druthion_test.%I from anon', r.privilege_type, r.relname);
    v_removed := v_removed + 1;
  end loop;

  raise notice '--- anon: % table/sequence privilege(s) removed. Schema USAGE is KEPT -- PostgREST needs it to reach fn_platform_initialized(). ---', v_removed;
end $$;

-- ⚠️ `authenticated` SEQUENCE privileges are deliberately NOT swept. Every
--    bigserial primary key the client inserts into needs USAGE on its sequence,
--    and revoking it would break app_user, role and user_role creation with an
--    error that looks nothing like a permissions decision. The deny-by-default
--    in PART 3 stops NEW sequences inheriting one; existing ones stay.

-- ============================================================================
-- PART 6b -- The eight Stage 2A transaction tables: authenticated DELETE stays
--            revoked, whichever migration runs first.
--
-- ⚠️ ORDER-INDEPENDENT ON PURPOSE. This file is numbered 190000 and Stage 2A is
--    200000, so normally this runs first and there is DELETE here to remove.
--    But if Stage 2A is applied first it will have removed it already, and this
--    block then records nothing and changes nothing. Either way the end state is
--    the same and each rollback restores only its own removal. Stage 2A's own
--    "authenticated NEVER had DELETE" counterfactual is exactly this case.
-- ============================================================================
do $$
declare
  r record;
  v_removed int := 0;
  v_eight text[] := array['ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                          'payment','payment_allocation','receipt','receipt_allocation'];
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then return; end if;

  for r in
    select c.relname
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    cross join lateral aclexplode(c.relacl) a
    join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit' and c.relname = any(v_eight)
      and g.rolname = 'authenticated' and a.privilege_type = 'DELETE'
    order by 1
  loop
    insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
    values ('20260913190000_harden_druthion_client_acl', r.relname, 'authenticated', 'DELETE', 'REVOKED')
    on conflict do nothing;
    execute format('revoke delete on druthion_test.%I from authenticated', r.relname);
    v_removed := v_removed + 1;
  end loop;

  if v_removed = 0 then
    raise notice 'Stage 2A tables: authenticated already held no DELETE. Nothing recorded.';
  else
    raise notice 'Stage 2A tables: DELETE removed from authenticated on % table(s).', v_removed;
  end if;
end $$;

-- ============================================================================
-- PART 7 -- Closing assertions. Inside the transaction, so a violation rolls
--           the whole thing back.
-- ============================================================================
do $$
declare v_detail text; v_count int;
begin
  -- ⚠️ THE ONE THAT MATTERS MOST. Re-derived from pg_policy, not from the
  --    keep-list above: if any function named in a live policy has lost
  --    `authenticated` EXECUTE, every read of that table is now broken and this
  --    migration has taken the product down. Measurement 2 is why.
  select string_agg(distinct fn.proname || ' (used by ' || pol.polname || ')', ', ') into v_detail
  from pg_policy pol
  join pg_class c on c.oid = pol.polrelid
  join pg_namespace n on n.oid = c.relnamespace
  join pg_proc fn on fn.pronamespace = n.oid
  where n.nspname = 'app_audit'
    and (pg_get_expr(pol.polqual, pol.polrelid) like '%' || fn.proname || '(%'
      or pg_get_expr(pol.polwithcheck, pol.polrelid) like '%' || fn.proname || '(%')
    and not has_function_privilege('authenticated', fn.oid, 'EXECUTE');
  if v_detail is not null then
    raise exception
      'FAIL: these functions are named in an RLS policy but authenticated can no longer execute them: %. '
      'Every read gated by those policies would now fail. Nothing was changed.', v_detail;
  end if;
  raise notice 'Every function named in a policy is still executable by authenticated.';

  -- The pre-authentication flow still works.
  if to_regprocedure('admin.fn_platform_initialized()') is not null
     and exists (select 1 from pg_roles where rolname = 'anon')
     and not has_function_privilege('anon', 'admin.fn_platform_initialized()', 'EXECUTE') then
    raise exception 'FAIL: anon lost EXECUTE on fn_platform_initialized(). The sign-in screen could not tell an uninstalled platform from a signed-out one. Nothing was changed.';
  end if;
  if exists (select 1 from pg_roles where rolname = 'anon')
     and not has_schema_privilege('anon', 'app_audit', 'USAGE') then
    raise exception 'FAIL: anon lost USAGE on app_audit; PostgREST could not reach fn_platform_initialized(). Nothing was changed.';
  end if;

  -- Nothing else is anon-reachable.
  select count(*) into v_count
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'app_audit' and p.prokind = 'f'
    and p.proname <> 'fn_platform_initialized'
    and has_function_privilege('anon', p.oid, 'EXECUTE');
  if v_count > 0 then
    raise exception 'FAIL: % function(s) besides fn_platform_initialized are still executable by anon.', v_count;
  end if;

  select count(*) into v_count
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit' and g.rolname = 'anon';
  if v_count > 0 then
    raise exception 'FAIL: anon still holds % relation privilege(s) in druthion_test.', v_count;
  end if;

  -- No client role holds TRUNCATE anywhere. RLS cannot gate it.
  select string_agg(c.relname, ', ') into v_detail
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname = 'app_audit' and g.rolname in ('anon', 'authenticated')
    and a.privilege_type in ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN');
  if v_detail is not null then
    raise exception 'FAIL: a client role still holds a non-data privilege on: %.', v_detail;
  end if;
  raise notice 'No client role holds TRUNCATE, REFERENCES, TRIGGER or MAINTAIN anywhere in the schema.';

  -- ⚠️ The backend must not have been caught by any of the sweeps above.
  if not has_schema_privilege('service_role', 'app_audit', 'USAGE') then
    raise exception 'FAIL: service_role lost USAGE on druthion_test.';
  end if;
  select count(*) into v_count
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'app_audit' and c.relkind in ('r','p')
    and not has_table_privilege('service_role', c.oid, 'SELECT');
  if v_count > 0 then
    raise exception 'FAIL: service_role lost SELECT on % table(s).', v_count;
  end if;
  raise notice 'service_role access intact.';

  -- And this file changed no policy.
  select count(*) into v_count from pg_policies where schemaname = 'app_audit';
  raise notice 'Policies in app_audit: % (this migration creates and drops none).', v_count;
end $$;

do $$
declare v_fn int; v_tbl int;
begin
  select count(*) into v_fn from app_audit.acl_restore_point
  where migration = '20260913190000_harden_druthion_client_acl' and privilege = 'EXECUTE';
  select count(*) into v_tbl from app_audit.acl_restore_point
  where migration = '20260913190000_harden_druthion_client_acl' and privilege <> 'EXECUTE';
  raise notice '';
  raise notice '--- Client ACL hardened: % function grant(s) and % relation grant(s) recorded for rollback ---', v_fn, v_tbl;
  raise notice 'Future objects in app_audit are deny-by-default for anon and authenticated. PUBLIC EXECUTE on new functions is NOT covered -- see the note above PART 3.';
  raise notice 'Each future migration must state the client grants its object needs, after its RLS is defined.';
end $$;

commit;

notify pgrst, 'reload schema';

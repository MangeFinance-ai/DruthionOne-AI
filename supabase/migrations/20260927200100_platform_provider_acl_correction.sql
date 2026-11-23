-- Druthion One -- M-A correction: remove unintended service_role access from the
-- trusted provider identity objects.
--
-- ============================================================================
-- WHAT WENT WRONG, AND WHY THE ORIGINAL MIGRATION LOOKED CORRECT
-- ============================================================================
-- 20260927200000_platform_provider_identity.sql states, in PART 5, that no client role
-- holds any privilege on admin.platform_provider and that service_role is deliberately
-- NOT granted access. Its closing assertions then check anon, authenticated and PUBLIC --
-- and pass.
--
-- ⚠️ IT NEVER CHECKED service_role, AND IT NEVER REVOKED FROM service_role. That was the
--    defect. The migration reasoned "I issued no GRANT to service_role, therefore
--    service_role has nothing", which is false on this database.
--
-- This project carries schema-level default privileges (measured live):
--
--     postgres / tables     in schema admin ->  {service_role=arwdDxtm/postgres}
--     postgres / sequences  in schema admin ->  {service_role=rwU/postgres}
--     postgres / functions  in schema admin ->  {service_role=X/postgres}
--
-- ALTER DEFAULT PRIVILEGES applies at CREATE time, silently, to every future object in
-- the schema. So the moment 20260927200000 created the table and the function,
-- service_role received full table DML *and* EXECUTE on the resolver -- with no GRANT
-- statement anywhere in the migration, and with the migration's own post-conditions
-- reporting success.
--
-- ⚠️ THE GENERAL LESSON, WORTH MORE THAN THIS FIX: ON THIS DATABASE, "I ISSUED NO GRANT"
--    IS NOT EVIDENCE THAT A ROLE HAS NO PRIVILEGE. Any future migration that creates an
--    object in schema admin and intends it to be unreachable must REVOKE from
--    service_role explicitly, and must ASSERT the absence afterwards. The absence of a
--    GRANT proves nothing here.
--
-- ⚠️ rolbypassrls = true ON service_role IS A SEPARATE AXIS AND IS NOT WHAT THIS FIXES.
--    BYPASSRLS means row-level security would not filter service_role's rows; it does not
--    itself confer any table privilege. Before this correction service_role could read and
--    write admin.platform_provider because it held real privileges -- RLS being enabled
--    with zero policies did not stop it, because privileges are checked first and BYPASSRLS
--    removes the second gate. After this correction the privilege gate denies it, and
--    BYPASSRLS has nothing left to bypass.
--
-- ============================================================================
-- SCOPE -- deliberately one thing
-- ============================================================================
-- Removes service_role's privileges on exactly two objects. That is all.
--
-- NOT DONE HERE:
--   * ALTER DEFAULT PRIVILEGES is NOT changed. It affects every object in schema admin,
--     including D1-owned ones, and every future migration by either developer. Narrowing
--     it is a platform-wide decision that belongs in its own reviewed change with both
--     developers informed -- not smuggled into a two-object correction.
--   * no change to RLS, policies, the provider row, admin.organization, any authority
--     function, any D1 object, hierarchy behaviour, or fn_effective_interface_privileges
--   * no other object in any schema is touched
--   * 20260927200000 is NOT edited. It is applied and committed; the ledger records it.
--     Corrections go forward.
--
-- Reversible: supabase/rollbacks/20260927200100_platform_provider_acl_correction_rollback.sql
-- Verified by: supabase/probes/platform_provider_identity_verify.sql (checks 19 and 20)

begin;

-- ============================================================================
-- PART 0 -- Behaviour-neutrality baseline, oid-keyed, before anything changes.
-- ============================================================================
create temporary table _maacl_pre_definitions on commit drop as
select p.oid                            as fn_oid,
       p.oid::regprocedure::text        as signature,
       md5(pg_get_functiondef(p.oid))   as definition_hash
from pg_proc p
where p.oid = any (array[
  to_regprocedure('admin.fn_user_holds_admin_role(bigint)'),
  to_regprocedure('admin.fn_is_confirmed_administrator()'),
  to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)'),
  to_regprocedure('admin.fn_effective_interface_privileges(bigint,bigint)'),
  to_regprocedure('admin.fn_platform_root_organization_picker()'),
  to_regprocedure('admin.fn_can_access_organization(bigint)')
]::oid[]);

-- ============================================================================
-- PART 1 -- Preflight. Ten requirements, every one asserted against the catalog.
--
-- ⚠️ THE PRIVILEGE LETTER SET IS VERSION-DEPENDENT AND THIS IS NOT PEDANTRY.
--    MAINTAIN ('m') exists only on PostgreSQL 17 and later. The live ACL reported for
--    this project is `arwdDxtm` -- eight letters, including 'm' -- which means the live
--    server is 17+. A plain has_table_privilege(..., 'MAINTAIN') raises
--    "unrecognized privilege type" on 16 and earlier, so every reference to it below is
--    gated on server_version_num. The REVOKE itself needs no gate: REVOKE ALL removes
--    whatever the server supports.
-- ============================================================================
do $preflight$
declare
  v_provider_id    bigint;
  v_resolver_id    bigint;
  v_rows           int;
  v_priv           text;
  v_expected       text[];
  v_held           text[] := array[]::text[];
  v_missing        text[] := array[]::text[];
  v_has_execute    boolean;
  v_pg17           boolean := current_setting('server_version_num')::int >= 170000;
begin
  -- 1 / 2 -- both objects exist ---------------------------------------------
  if to_regclass('admin.platform_provider') is null then
    raise exception 'admin.platform_provider does not exist. Migration 20260927200000 is not applied; there is nothing to correct. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.fn_provider_organization_id() does not exist. Migration 20260927200000 is not applied; there is nothing to correct. Nothing was changed.';
  end if;

  -- 3 -- exactly one provider row -------------------------------------------
  select count(*) into v_rows from admin.platform_provider;
  if v_rows <> 1 then
    raise exception 'admin.platform_provider holds % row(s), expected exactly 1. This correction will not run against an unexpected provider state. Nothing was changed.', v_rows;
  end if;
  select organization_id into v_provider_id from admin.platform_provider;

  -- 4 -- the resolver returns that provider ---------------------------------
  select admin.fn_provider_organization_id() into v_resolver_id;
  if v_resolver_id is distinct from v_provider_id then
    raise exception 'fn_provider_organization_id() returned %, but the designated provider is %. Nothing was changed.', v_resolver_id, v_provider_id;
  end if;

  -- 5 -- RLS enabled ---------------------------------------------------------
  if not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                 where n.nspname = 'admin' and c.relname = 'platform_provider' and c.relrowsecurity) then
    raise exception 'Row level security is not enabled on admin.platform_provider. Nothing was changed.';
  end if;

  -- 6 -- zero policies -------------------------------------------------------
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'platform_provider') then
    raise exception 'A policy exists on admin.platform_provider. This table is intended to have none, and this correction will not run against an unexpected policy state. Nothing was changed.';
  end if;

  -- 7 -- authenticated / anon / PUBLIC still hold nothing --------------------
  -- ⚠️ CHECKED BEFORE THE FIX, NOT ONLY AFTER. If one of them had acquired a privilege
  --    in the meantime, this correction is not the change that should be running.
  foreach v_priv in array array['anon','authenticated','public'] loop
    if has_table_privilege(v_priv, 'admin.platform_provider', 'SELECT')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'INSERT')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'UPDATE')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'DELETE') then
      raise exception 'Role % already holds a privilege on admin.platform_provider. That is a separate defect from the one this migration corrects. Nothing was changed.', v_priv;
    end if;
  end loop;

  -- 8 -- the six authority functions are all present -------------------------
  if (select count(*) from _maacl_pre_definitions) <> 6 then
    raise exception 'Expected 6 existing authority functions to hash, found %. Nothing was changed.',
      (select count(*) from _maacl_pre_definitions);
  end if;

  -- 9 -- CAPTURE the service_role table privileges this migration will remove
  --
  -- ⚠️ THE FULL SET IS REQUIRED, NOT A SUBSET, AND THE REASON IS THE ROLLBACK.
  --    The paired rollback restores service_role's privileges by re-deriving them from
  --    pg_default_acl -- the same default privileges that granted them in the first
  --    place. That restoration is exact only if what is removed here is exactly what the
  --    default ACL grants. If service_role holds a strict subset (someone revoked part of
  --    it by hand), the rollback would over-restore, so this refuses and asks for a human
  --    decision instead of quietly making the pair asymmetric.
  -- ⚠️ array_append, NOT `v_expected || 'MAINTAIN'`. THIS IS A MEASURED BUG, NOT A STYLE
  --    CHOICE. PostgreSQL offers both `anyarray || anyelement` and `anyarray || anyarray`.
  --    With an UNTYPED string literal on the right it cannot choose, resolves to the
  --    array form, and tries to parse 'MAINTAIN' as an array literal:
  --        ERROR: malformed array literal: "MAINTAIN"
  --    The first draft of this migration used `||` and ran clean on a PostgreSQL 16
  --    fixture -- because on 16 this branch never executes. It failed on the first run
  --    against a PostgreSQL 17 fixture, which is the version this database actually is.
  --    array_append is unambiguous.
  v_expected := array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'];
  if v_pg17 then
    v_expected := array_append(v_expected, 'MAINTAIN');
  end if;

  foreach v_priv in array v_expected loop
    if has_table_privilege('service_role', 'admin.platform_provider', v_priv) then
      v_held := v_held || v_priv;
    else
      v_missing := v_missing || v_priv;
    end if;
  end loop;

  if array_length(v_held, 1) is null then
    raise exception 'service_role holds NO privilege on admin.platform_provider. The defect this migration corrects is not present -- it may already have been corrected. Nothing was changed.';
  end if;
  if array_length(v_missing, 1) is not null then
    raise exception 'service_role holds only a PARTIAL privilege set on admin.platform_provider (held: %; absent: %). Expected the complete set granted by the schema default privileges. A partial set means something other than ALTER DEFAULT PRIVILEGES shaped this ACL, and the paired rollback could not restore it exactly. Investigate before correcting. Nothing was changed.',
      array_to_string(v_held, ', '), array_to_string(v_missing, ', ');
  end if;

  -- 10 -- CAPTURE the service_role EXECUTE state on the resolver -------------
  --
  -- ⚠️ MEASURED, NOT ASSUMED. The function default ACL ({service_role=X/postgres}) makes
  --    EXECUTE overwhelmingly likely, and it is what the fixture reproduction showed. It
  --    is still read from the catalog here, and the revoke below is conditional on it, so
  --    that this migration is honest about what it actually removed either way.
  v_has_execute := has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE');

  raise notice 'Preflight passed.';
  raise notice '  provider organization_id ........ %', v_provider_id;
  raise notice '  service_role TABLE privileges ... % (all will be revoked)', array_to_string(v_held, ', ');
  raise notice '  service_role EXECUTE on resolver  % ', case when v_has_execute then 'HELD (will be revoked)' else 'not held (nothing to revoke)' end;
  raise notice '  server_version_num .............. % (MAINTAIN %)',
    current_setting('server_version_num'), case when v_pg17 then 'supported' else 'not supported on this version' end;
end $preflight$;

-- ============================================================================
-- PART 2 -- The correction.
--
-- ⚠️ REVOKE ALL PRIVILEGES, NOT AN ENUMERATED LIST. An enumerated list would silently
--    miss any privilege type a future PostgreSQL adds -- which is exactly how MAINTAIN
--    would have been missed had this been written before 17. REVOKE ALL removes every
--    privilege type the server supports, now and later.
--
-- ⚠️ REVOKE IS NOT CONDITIONAL AND DOES NOT ERROR ON A PRIVILEGE THAT IS NOT HELD.
--    PART 1 has already proved the table set is complete. The function revoke is issued
--    unconditionally too: if PART 1 found no EXECUTE, this is a documented no-op, and a
--    no-op REVOKE is not an error in PostgreSQL. What the migration ACTUALLY removed is
--    reported by the PART 1 notices and proved by PART 3.
-- ============================================================================
revoke all privileges on table admin.platform_provider from service_role;

revoke all privileges on function admin.fn_provider_organization_id() from service_role;

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $postcondition$
declare
  v_priv       text;
  v_privs      text[];
  v_changed    text;
  v_present    int;
  v_pg17       boolean := current_setting('server_version_num')::int >= 170000;
begin
  -- 3.1 service_role holds no table privilege of any type --------------------
  -- array_append for the reason given in PART 1 -- `||` with an untyped literal is
  -- ambiguous and raises "malformed array literal" on PostgreSQL 17.
  v_privs := array['SELECT','INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'];
  if v_pg17 then
    v_privs := array_append(v_privs, 'MAINTAIN');
  end if;
  foreach v_priv in array v_privs loop
    if has_table_privilege('service_role', 'admin.platform_provider', v_priv) then
      raise exception 'POST-CONDITION FAILED: service_role still holds % on admin.platform_provider.', v_priv;
    end if;
  end loop;

  -- 3.2 service_role cannot execute the resolver ------------------------------
  if has_function_privilege('service_role', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: service_role still holds EXECUTE on admin.fn_provider_organization_id().';
  end if;

  -- 3.3 the roles that were already clean are still clean ---------------------
  -- ⚠️ A REVOKE AIMED AT ONE ROLE SHOULD NOT MOVE ANOTHER ROLE'S ACL, but asserting it
  --    costs one loop and turns "should not" into "did not".
  foreach v_priv in array array['anon','authenticated','public'] loop
    if has_table_privilege(v_priv, 'admin.platform_provider', 'SELECT')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'INSERT')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'UPDATE')
       or has_table_privilege(v_priv, 'admin.platform_provider', 'DELETE') then
      raise exception 'POST-CONDITION FAILED: role % now holds a privilege on admin.platform_provider.', v_priv;
    end if;
    if has_function_privilege(v_priv, 'admin.fn_provider_organization_id()', 'EXECUTE') then
      raise exception 'POST-CONDITION FAILED: role % now holds EXECUTE on the resolver.', v_priv;
    end if;
  end loop;

  -- 3.4 RLS still enabled, still no policies ---------------------------------
  if not exists (select 1 from pg_class c join pg_namespace n on n.oid = c.relnamespace
                 where n.nspname = 'admin' and c.relname = 'platform_provider' and c.relrowsecurity) then
    raise exception 'POST-CONDITION FAILED: row level security is no longer enabled on admin.platform_provider.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'admin' and tablename = 'platform_provider') then
    raise exception 'POST-CONDITION FAILED: a policy now exists on admin.platform_provider.';
  end if;

  -- 3.5 the provider row and the resolver output are unchanged ---------------
  if (select count(*) from admin.platform_provider) <> 1 then
    raise exception 'POST-CONDITION FAILED: admin.platform_provider no longer holds exactly one row.';
  end if;
  if (select organization_id from admin.platform_provider)
     is distinct from admin.fn_provider_organization_id() then
    raise exception 'POST-CONDITION FAILED: the resolver no longer agrees with the designated provider row.';
  end if;
  if not exists (select 1 from admin.organization o
                 join admin.platform_provider pp on pp.organization_id = o.organization_id
                 where o.organization_code = 'DRUTHION_PLATFORM'
                   and o.parent_organization_id is null
                   and o.status = true) then
    raise exception 'POST-CONDITION FAILED: the designated provider is no longer the active root carrying organization_code = DRUTHION_PLATFORM.';
  end if;

  -- 3.6 no authorization behaviour changed ------------------------------------
  select count(*) into v_present
  from _maacl_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 6 then
    raise exception 'POST-CONDITION FAILED: % of 6 baselined authority functions still exist by oid.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _maacl_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: this correction must change no authorization behaviour, but these function definitions differ: %', v_changed;
  end if;

  -- 3.7 the default privileges were NOT touched -------------------------------
  -- ⚠️ ASSERTED AS A NON-CHANGE. This migration deliberately leaves ALTER DEFAULT
  --    PRIVILEGES alone; proving it did not drift is the cheapest way to keep that
  --    promise honest, and it makes the rollback's restoration source verifiable.
  if not exists (
    select 1 from pg_default_acl d
    join pg_namespace n on n.oid = d.defaclnamespace
    cross join lateral aclexplode(d.defaclacl) a
    where n.nspname = 'admin' and d.defaclobjtype = 'r'
      and a.grantee = 'service_role'::regrole) then
    raise exception 'POST-CONDITION FAILED: the schema-level default table privileges for service_role in schema admin are gone. This migration must not change ALTER DEFAULT PRIVILEGES, and the paired rollback derives its restoration from them.';
  end if;

  raise notice 'M-A ACL correction complete. service_role holds no privilege on admin.platform_provider and cannot execute admin.fn_provider_organization_id().';
  raise notice 'ALTER DEFAULT PRIVILEGES is unchanged -- any FUTURE object created in schema admin will grant service_role again. Every such migration must revoke explicitly.';
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- DELIBERATELY NOT ISSUED, for the same reason as
-- 20260927200000.
--
-- This migration only narrows privileges. Nothing becomes API-reachable, and
-- admin.platform_provider was never added to the schema cache (20260927200000 issued no
-- reload either). A reload would add it, after which an unauthorized request returns a
-- permission error that confirms the table exists, instead of PGRST205 "could not find
-- the table", which confirms nothing.
-- ============================================================================

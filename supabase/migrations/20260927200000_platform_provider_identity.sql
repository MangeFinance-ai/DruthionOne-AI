-- Druthion One -- M-A: trusted platform provider identity.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Platform authority on this database is currently anchored to an EDITABLE
-- BUSINESS CODE. Measured, not inferred -- `organization_code = 'DRUTHION_PLATFORM'`
-- appears six times across four live authorization functions:
--
--     admin.fn_user_holds_admin_role(bigint)                  1 occurrence
--     admin.fn_is_confirmed_administrator_in_org(bigint)      1
--     admin.fn_effective_interface_privileges(bigint,bigint)  2  (arm 3 + the outer ceiling)
--     admin.fn_platform_root_organization_picker()            2
--
-- admin.fn_is_confirmed_administrator() is fn_user_holds_admin_role(fn_caller_user_id()),
-- and that predicate is the root of admin.organization's UPDATE/DELETE policies, the
-- organization_application write policies, every application/module/interface/privilege
-- write policy, fn_can_create_role, fn_can_manage_role and the hierarchy trigger.
--
-- ⚠️ THE RISK IS NOT TENANT ESCALATION. A customer cannot forge it: creating a root is
--    refused by fn_can_create_organization (NULL parent requires a confirmed administrator)
--    and promoting a child to root is refused by fn_can_update_organization ("child cannot
--    become a new root"). Each of the six occurrences is additionally paired with
--    `parent_organization_id IS NULL AND status = true`.
--
--    The risk is FRAGILITY AND INSIDER REACH. Nothing guards organization_code on UPDATE:
--    trg_protect_organization_hierarchy fires `BEFORE UPDATE OF parent_organization_id`
--    only. Renaming the provider row in the ordinary Organization Hub edit form -- or
--    deactivating it -- revokes every administrator's authority across the whole platform,
--    in one transaction, with no error and no warning.
--
-- ============================================================================
-- WHAT THIS MIGRATION DOES, AND WHAT IT DELIBERATELY DOES NOT
-- ============================================================================
-- It introduces a trusted provider identity ALONGSIDE the string match and PROVES the two
-- agree. It changes no authorization behaviour whatsoever.
--
-- ⚠️ IT DOES NOT REWIRE THE SIX OCCURRENCES, AND THAT ORDERING IS THE WHOLE POINT.
--    Rewiring them in the same transaction that first populates the new table would mean a
--    wrong backfill locks every administrator out of the system -- including the account
--    needed to fix it -- with the old identity already gone. This migration establishes and
--    proves the foundation; a later, separate migration consumes it, against a table whose
--    contents have by then been verified in production.
--
-- NOT DONE HERE (each is its own reviewed change):
--   * no modification to fn_user_holds_admin_role, fn_is_confirmed_administrator,
--     fn_is_confirmed_administrator_in_org, fn_effective_interface_privileges,
--     fn_platform_root_organization_picker or fn_can_access_organization
--     -- their definitions are hash-checked below and must come out byte-identical
--   * no hierarchy scope function (M-B)
--   * no cycle or concurrency protection (deferred; a write-path trigger change)
--   * no caller validation on fn_effective_interface_privileges (M-C)
--   * no change to any RLS policy, on admin.organization or anywhere else
--   * no ALTER on admin.organization -- specifically NOT organization_type (whose CHECK
--     permits exactly one value) and NOT a provider boolean. Both would put the marker on a
--     column reachable by organization_update, whose WITH CHECK is fn_can_update_organization
--     -- a function that never inspects either column. A tenant administrator holding
--     ORGANIZATIONS/UPDATE on their own organization could then designate themselves the
--     provider with one PostgREST call. A separate table is not reachable from that policy
--     at all, which is why the marker lives in one.
--   * no D1-owned object touched: app_user, user_creation_request, user_organization,
--     user_context and user_role are read by nothing here.
--
-- Reversible: supabase/rollbacks/20260927200000_platform_provider_identity_rollback.sql
-- Verified by: supabase/probes/platform_provider_identity_verify.sql

begin;

-- ============================================================================
-- PART 0 -- Behaviour-neutrality baseline.
--
-- ⚠️ CAPTURED BEFORE ANYTHING IS CREATED, AND BY oid, NOT BY NAME. A CREATE OR REPLACE
--    keeps the oid and changes the definition -- caught by the hash. A DROP and recreate
--    changes the oid -- caught by the row count. Name-only lookup would miss both on an
--    overloaded routine, and three of these six take arguments.
-- ============================================================================
create temporary table _ma_pre_definitions on commit drop as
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
-- PART 1 -- Preflight. Refuse on anything unexpected rather than guess.
--
-- ⚠️ LIVE STATE IS THE AUTHORITY, NOT MIGRATION HISTORY. This project's repository
--    migrations and the Supabase ledger share no version numbers: the ledger records an
--    EXECUTION timestamp in `version` and the source identity in `name`, applied in an
--    order that is not repository order. Two migrations known to be live
--    (20260925100001, 20260925100002) exist in no file on any branch. So nothing below
--    is inferred from a filename; every precondition is asked of the catalog.
-- ============================================================================
do $preflight$
declare
  v_provider_count int;
  v_provider_id    bigint;
  v_missing        text;
begin
  -- 1.1 required schema and roles -------------------------------------------
  if to_regnamespace('admin') is null then
    raise exception 'Schema "admin" does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise exception 'Role "authenticated" does not exist; this is not a Supabase database. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    raise exception 'Role "anon" does not exist; this is not a Supabase database. Nothing was changed.';
  end if;

  -- 1.2 the table this migration reads --------------------------------------
  if to_regclass('admin.organization') is null then
    raise exception 'admin.organization does not exist. Nothing was changed.';
  end if;
  foreach v_missing in array array['organization_id','organization_code','parent_organization_id','status'] loop
    if not exists (select 1 from information_schema.columns
                   where table_schema='admin' and table_name='organization' and column_name=v_missing) then
      raise exception 'admin.organization.% does not exist. Nothing was changed.', v_missing;
    end if;
  end loop;

  -- 1.3 neither new object may already exist, under any definition ----------
  if to_regclass('admin.platform_provider') is not null then
    raise exception 'admin.platform_provider already exists. Inspect it before proceeding -- this migration will not adopt an object it did not create. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is not null then
    raise exception 'admin.fn_provider_organization_id() already exists. Nothing was changed.';
  end if;
  -- ⚠️ ALSO CHECK FOR AN UNEXPECTED OBJECT OF ANY KIND UNDER EITHER NAME. to_regclass
  --    covers relations and to_regprocedure covers this exact signature; a view, a
  --    different overload, or a type squatting on the name would otherwise surface as a
  --    confusing CREATE failure half way through.
  if exists (select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
             where n.nspname='admin' and c.relname='platform_provider') then
    raise exception 'An object named admin.platform_provider already exists. Nothing was changed.';
  end if;
  if exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
             where n.nspname='admin' and p.proname='fn_provider_organization_id') then
    raise exception 'A routine named admin.fn_provider_organization_id already exists (possibly a different overload). Nothing was changed.';
  end if;

  -- 1.4 the six functions whose definitions must not change must all be present
  if (select count(*) from _ma_pre_definitions) <> 6 then
    raise exception 'Expected 6 existing authority functions to hash, found %. One of them is absent or has an unexpected signature; this migration asserts they are unchanged and cannot do so. Nothing was changed.',
      (select count(*) from _ma_pre_definitions);
  end if;

  -- 1.5 EXACTLY ONE current provider ----------------------------------------
  -- ⚠️ NOT HARDCODED. The id is resolved, asserted unique, and never written as a literal.
  --    Zero rows means the string identity is already broken; more than one means the
  --    identity is ambiguous and picking a winner would be a guess.
  select count(*), min(organization_id)
    into v_provider_count, v_provider_id
  from admin.organization
  where organization_code = 'DRUTHION_PLATFORM'
    and parent_organization_id is null
    and status = true;

  if v_provider_count = 0 then
    raise exception 'No active root organization carries organization_code = DRUTHION_PLATFORM. There is nothing to designate as the trusted provider, and platform authority is already broken on this database. Nothing was changed.';
  end if;
  if v_provider_count > 1 then
    raise exception '% active root organizations carry organization_code = DRUTHION_PLATFORM. Provider identity is ambiguous and this migration will not choose one. Nothing was changed.', v_provider_count;
  end if;

  -- 1.6 restated explicitly, because the closing assertion depends on it ----
  if not exists (select 1 from admin.organization
                 where organization_id = v_provider_id and parent_organization_id is null) then
    raise exception 'The resolved provider organization % does not have parent_organization_id IS NULL. Nothing was changed.', v_provider_id;
  end if;

  raise notice 'Preflight passed. Provider organization resolved to organization_id % by string identity.', v_provider_id;
end $preflight$;

-- ============================================================================
-- PART 2 -- admin.platform_provider
--
-- ⚠️ "AT MOST ONE" IS ENFORCED BY THE TYPE SYSTEM, NOT BY A TRIGGER.
--    `singleton boolean PRIMARY KEY CHECK (singleton)` admits exactly one value -- true --
--    and a primary key admits it once. A second row is impossible: there is no second
--    legal key. A trigger could be disabled, deferred, or bypassed by a superuser session;
--    a primary key cannot.
--
-- ⚠️ organization_id IS THE IDENTITY. organization_code is not referenced here at all, which
--    is the entire point: renaming an organization's business code -- the provider's own, or
--    anyone else's -- moves nothing. Provider identity survives a code edit because it was
--    never keyed on the code.
--
-- ⚠️ ON DELETE RESTRICT IS DELIBERATE. Deleting the provider organization while it is the
--    designated provider must fail loudly. CASCADE would silently leave the platform with no
--    provider; SET NULL is impossible on a NOT NULL column and would be wrong anyway.
-- ============================================================================
create table admin.platform_provider (
  organization_id bigint      not null
                              references admin.organization(organization_id)
                              on update cascade
                              on delete restrict,
  singleton       boolean     not null default true,
  designated_at   timestamptz not null default now(),
  constraint platform_provider_pkey       primary key (singleton),
  constraint platform_provider_singleton  check (singleton)
);

comment on table admin.platform_provider is
  'The one organization that is the platform provider (Druthion Platform Operations). Keyed by organization_id, never by organization_code, so a business-code edit cannot move provider identity. At most one row: singleton is a boolean primary key constrained to true. Written by migration only; no client role holds any privilege on it. Read through admin.fn_provider_organization_id().';
comment on column admin.platform_provider.organization_id is
  'The provider organization. ON DELETE RESTRICT: removing it while designated must fail rather than silently leave the platform providerless.';
comment on column admin.platform_provider.singleton is
  'Always true. Primary key + CHECK(singleton) makes a second row structurally impossible.';

-- ============================================================================
-- PART 3 -- Backfill from the current string identity.
--
-- The SELECT repeats the preflight predicate exactly; preflight has already proved it
-- returns one row. No literal id appears anywhere in this migration.
-- ============================================================================
insert into admin.platform_provider (organization_id)
select o.organization_id
from admin.organization o
where o.organization_code = 'DRUTHION_PLATFORM'
  and o.parent_organization_id is null
  and o.status = true;

-- ============================================================================
-- PART 4 -- admin.fn_provider_organization_id()
--
-- ⚠️ SECURITY DEFINER IS REQUIRED, NOT STYLISTIC. No client role holds SELECT on
--    admin.platform_provider (PART 5), so a SECURITY INVOKER function would return NULL for
--    every caller that is not the owner -- i.e. it would fail open into "there is no
--    provider" precisely when consulted by the roles that matter.
--
-- ⚠️ IT FAILS CLOSED. No row -> NULL. Every future consumer must treat NULL as "no provider
--    is designated" and DENY, never as a wildcard. That contract is stated here because the
--    function cannot enforce what its callers do with a NULL.
--
-- ⚠️ NO `limit 1` AND NO `max()`. Reading a single scalar from a table that structurally
--    holds at most one row should be written as exactly that. If the structural guarantee
--    were ever lost, this returning two rows and erroring is the correct, loud outcome --
--    silently picking a winner is how an ambiguous provider identity survives unnoticed.
-- ============================================================================
create function admin.fn_provider_organization_id()
returns bigint
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select pp.organization_id from admin.platform_provider pp;
$function$;

comment on function admin.fn_provider_organization_id() is
  'The trusted platform provider organization_id, or NULL when none is designated. SECURITY DEFINER because no client role may read admin.platform_provider directly. Consumers must treat NULL as deny. Not granted to anon or authenticated: no client invokes it, and future consumers are SECURITY DEFINER routines that execute as the owner.';

-- ============================================================================
-- PART 5 -- RLS and grants.
--
-- ⚠️ RLS ENABLED WITH ZERO POLICIES IS THE INTENT, NOT AN OVERSIGHT. Enabled-with-no-policy
--    denies every row to every non-owner role. Combined with the revokes below it is denied
--    twice: once by privilege, once by policy. The table is written by migrations, which run
--    as the owner and bypass both.
--
-- ⚠️ NO SERVICE_ROLE GRANT, WHICH DEPARTS FROM THIS PROJECT'S app_audit PRECEDENT.
--    Every app_audit table grants service_role full DML. That precedent exists because Edge
--    Functions write audit rows. Nothing writes this table but a migration: the four Edge
--    Functions in this repository (bootstrap-administrator, provision-app-user,
--    set-temporary-password, signup-user) have no reason to read or change provider identity.
--    Granting service_role "to match the pattern" would widen the surface for no caller.
--    Adding it later, when a real caller appears, is one line in a forward migration.
--
-- ⚠️ THE OWNER RETAINS EVERYTHING BY OWNERSHIP, AND THAT IS UNAVOIDABLE AND FINE.
--    The migration role owns the table and the function and can always read, write and
--    execute them. So can any superuser session. Documented rather than pretended away.
-- ============================================================================
alter table admin.platform_provider enable row level security;

revoke all on table admin.platform_provider from public;
revoke all on table admin.platform_provider from anon, authenticated;

-- ⚠️ REVOKE FROM PUBLIC FIRST, THEN GRANT NOTHING. EXECUTE on a new function is granted to
--    PUBLIC by default; leaving it would let every signed-in user -- and every anonymous
--    one -- resolve provider identity through PostgREST.
revoke all on function admin.fn_provider_organization_id() from public;
revoke all on function admin.fn_provider_organization_id() from anon, authenticated;

-- ============================================================================
-- PART 6 -- Closing assertions.
--
-- Every check below fails the whole transaction. Asserted, never assumed.
-- ============================================================================
do $postcondition$
declare
  v_rows          int;
  v_provider_id   bigint;
  v_string_id     bigint;
  v_resolver_id   bigint;
  v_changed       text;
  v_present       int;
begin
  -- 6.1 exactly one row ------------------------------------------------------
  select count(*) into v_rows from admin.platform_provider;
  if v_rows <> 1 then
    raise exception 'POST-CONDITION FAILED: admin.platform_provider holds % row(s), expected exactly 1.', v_rows;
  end if;
  select organization_id into v_provider_id from admin.platform_provider;

  -- 6.2 it equals the organization the string identity resolves to -----------
  select organization_id into v_string_id
  from admin.organization
  where organization_code = 'DRUTHION_PLATFORM'
    and parent_organization_id is null
    and status = true;
  if v_string_id is null then
    raise exception 'POST-CONDITION FAILED: the string identity now resolves to nothing.';
  end if;
  if v_provider_id <> v_string_id then
    raise exception 'POST-CONDITION FAILED: designated provider is organization %, string identity resolves to organization %. They must agree.', v_provider_id, v_string_id;
  end if;

  -- 6.3 the resolver returns the same id -------------------------------------
  select admin.fn_provider_organization_id() into v_resolver_id;
  if v_resolver_id is distinct from v_provider_id then
    raise exception 'POST-CONDITION FAILED: fn_provider_organization_id() returned %, expected %.', v_resolver_id, v_provider_id;
  end if;

  -- 6.4 structural singleton actually holds ----------------------------------
  -- Proved by construction rather than by attempting a second INSERT: this migration
  -- writes no row it does not intend to keep, and a caught-exception probe belongs in the
  -- disposable-database probe, not in a production migration.
  if not exists (select 1 from pg_constraint con
                 join pg_class c on c.oid = con.conrelid
                 join pg_namespace n on n.oid = c.relnamespace
                 where n.nspname='admin' and c.relname='platform_provider'
                   and con.contype='p' and pg_get_constraintdef(con.oid) = 'PRIMARY KEY (singleton)') then
    raise exception 'POST-CONDITION FAILED: the singleton primary key is not present as expected.';
  end if;
  if not exists (select 1 from pg_constraint con
                 join pg_class c on c.oid = con.conrelid
                 join pg_namespace n on n.oid = c.relnamespace
                 where n.nspname='admin' and c.relname='platform_provider'
                   and con.contype='c' and con.conname='platform_provider_singleton') then
    raise exception 'POST-CONDITION FAILED: the CHECK(singleton) constraint is not present.';
  end if;

  -- 6.5 RLS is enabled -------------------------------------------------------
  if not exists (select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
                 where n.nspname='admin' and c.relname='platform_provider' and c.relrowsecurity) then
    raise exception 'POST-CONDITION FAILED: row level security is not enabled on admin.platform_provider.';
  end if;
  if exists (select 1 from pg_policies where schemaname='admin' and tablename='platform_provider') then
    raise exception 'POST-CONDITION FAILED: a policy exists on admin.platform_provider. This table is intended to have none.';
  end if;

  -- 6.6 no client role holds any table privilege -----------------------------
  -- ⚠️ has_table_privilege('public', ...) IS CHECKED SEPARATELY. A privilege held via PUBLIC
  --    does not appear in a per-role check of any single role.
  foreach v_changed in array array['anon','authenticated','public'] loop
    if has_table_privilege(v_changed, 'admin.platform_provider', 'SELECT')
       or has_table_privilege(v_changed, 'admin.platform_provider', 'INSERT')
       or has_table_privilege(v_changed, 'admin.platform_provider', 'UPDATE')
       or has_table_privilege(v_changed, 'admin.platform_provider', 'DELETE') then
      raise exception 'POST-CONDITION FAILED: role % holds a privilege on admin.platform_provider.', v_changed;
    end if;
  end loop;

  -- 6.7 / 6.8 nobody but the owner may execute the resolver ------------------
  if has_function_privilege('public', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: PUBLIC can execute fn_provider_organization_id().';
  end if;
  if has_function_privilege('anon', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_provider_organization_id().';
  end if;
  if has_function_privilege('authenticated', 'admin.fn_provider_organization_id()', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated can execute fn_provider_organization_id(). No client requires it; see PART 4.';
  end if;

  -- 6.9 the resolver is SECURITY DEFINER with a pinned search_path -----------
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid=p.pronamespace
                 where n.nspname='admin' and p.proname='fn_provider_organization_id'
                   and p.prosecdef
                   and p.proconfig is not null
                   and exists (select 1 from unnest(p.proconfig) cfg where cfg like 'search\_path=%')) then
    raise exception 'POST-CONDITION FAILED: fn_provider_organization_id is not SECURITY DEFINER with an explicit search_path.';
  end if;

  -- 6.10 BEHAVIOUR NEUTRALITY -- no existing authority function changed ------
  select count(*) into v_present
  from _ma_pre_definitions h join pg_proc p on p.oid = h.fn_oid;
  if v_present <> 6 then
    raise exception 'POST-CONDITION FAILED: % of 6 baselined authority functions still exist by oid. One was dropped or recreated.', v_present;
  end if;

  select string_agg(h.signature, ', ') into v_changed
  from _ma_pre_definitions h
  join pg_proc p on p.oid = h.fn_oid
  where md5(pg_get_functiondef(p.oid)) <> h.definition_hash;
  if v_changed is not null then
    raise exception 'POST-CONDITION FAILED: this migration must change no existing authorization behaviour, but these function definitions differ: %', v_changed;
  end if;

  -- 6.11 admin.organization was not altered ----------------------------------
  if exists (select 1 from pg_constraint con
             join pg_class c on c.oid=con.conrelid join pg_namespace n on n.oid=c.relnamespace
             where n.nspname='admin' and c.relname='organization'
               and con.conname='organization_organization_type_check'
               and pg_get_constraintdef(con.oid) <> $q$CHECK ((organization_type = 'OPERATING_ENTITY'::text))$q$) then
    raise exception 'POST-CONDITION FAILED: organization_type CHECK was modified. This migration must not alter admin.organization.';
  end if;

  raise notice 'M-A complete. Trusted provider = organization_id %, agreeing with the current string identity. Six authority functions verified unchanged.', v_provider_id;
  raise notice 'Behaviour-neutrality baseline (record these; the probe prints the same values):';
  for v_changed in select h.signature || '  ' || h.definition_hash from _ma_pre_definitions h order by 1 loop
    raise notice '  %', v_changed;
  end loop;
end $postcondition$;

commit;

-- ============================================================================
-- PostgREST schema reload -- DELIBERATELY NOT ISSUED.
--
-- ⚠️ `notify pgrst, 'reload schema'` is NOT required here, and omitting it is the better
--    posture rather than an oversight.
--
--    Nothing in this migration is meant to be reachable through the API: the resolver is
--    granted to no client role, and no client role holds a privilege on the table. A reload
--    would add admin.platform_provider to PostgREST's schema cache, after which a request
--    for it returns a permission error -- which confirms the table exists. Without a reload
--    the same request returns PGRST205 "Could not find the table in the schema cache", which
--    confirms nothing. Measured on this project: that is exactly how the app_audit tables
--    behave today.
--
--    The cache will pick this table up on the next reload from any later migration. Nothing
--    depends on it doing so sooner.
--
--    If a future migration grants a client role access to either object, THAT migration must
--    issue the reload.
-- ============================================================================

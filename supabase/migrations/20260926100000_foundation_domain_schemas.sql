-- Druthion One — create the domain schemas (admin, mfin, wforce). Nothing moves.
-- Forward-only. Rollback: supabase/rollbacks/20260926100000_foundation_domain_schemas_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Every object this product owns lives in ONE schema, `admin` — a name
-- that reads like scratch space and is in fact the production schema of a
-- financial system. The platform is being organised by domain instead:
--
--     admin    platform administration, security, shared reference data
--     mfin     finance-domain canonical data
--     wforce   workforce-domain canonical data
--
-- docs/FOUNDATION-DOMAIN-SCHEMA.md is the design. This migration is its first
-- and smallest step: it creates the three schemas, grants them the same way
-- `admin` is granted, and MOVES NOTHING.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE DELIBERATELY DOES NOT DO
-- ============================================================================
-- It contains no `alter table … set schema`, and that is not an omission.
--
--   1. ⚠️ THE REPOSITORY IS NOT THE SOURCE OF TRUTH FOR THIS DATABASE.
--      `supabase/migrations/**` creates 19 tables; the application uses about
--      60. `organization`, `app_user`, `role`, `application`, `customer` and
--      `ar_invoice` are referenced by migrations and created by none of them.
--      `druthion_test_schema.sql` — the file whose name promises the baseline —
--      is 0 bytes. `supabase/audits/organization_context_asbuilt_audit.sql`
--      records `user_organization`, `user_context` and "roughly 45 RPC
--      functions" as live and "NOT reflected in any file under
--      supabase/migrations/".
--
--      Moving a table means knowing every policy, trigger, constraint and
--      function that names it. For most of these tables that text exists only
--      in the live database. Writing the move without reading it first is
--      guessing with a financial system.
--
--   2. ⚠️ AND IT COULD NOT BE TESTED. There is no reconstructible copy of this
--      database, so the only instance a move could be tried against is the
--      live one.
--
--   3. ⚠️ AND A MOVE ALONE IS NOT ENOUGH. 77 SECURITY DEFINER functions pin
--      `search_path = admin, pg_temp`. Moving their tables does not
--      update the pin, and a wrong pin does not fail at deploy time — it fails
--      at call time, in production, on whichever code path runs first.
--
--   4. ⚠️ AND POSTGREST WOULD NOT SERVE THE RESULT. `pgrst.db_schemas` is a
--      Supabase PROJECT SETTING, not something a migration can change. A table
--      moved into a schema that is not listed there is a 404 for a table that
--      exists.
--
--      ⚠️ SO: BEFORE ANY OBJECT MOVES, add `admin`, `mfin` and `wforce` to
--         Project Settings → API → Exposed schemas, and reload PostgREST.
--         This migration does not need that; the first move does.
--
-- Running this file on an empty schema set is therefore safe and reversible,
-- and running it changes no application behaviour whatsoever.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if any of the three names is already taken by
--           something this migration did not create.
--   PART 2  The three schemas.
--   PART 3  Grants and default privileges, mirroring `admin`'s
--           (20260908180000) exactly — usage to the API roles, everything to
--           service_role, and NOT a blanket table grant to `authenticated`.
--   PART 4  Closing assertions.
--
-- Schema: creates admin, mfin, wforce. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
-- ⚠️ A NAME COLLISION IS A STOP, NOT A MERGE. If `admin` already exists and
--    holds objects, this migration has either already run or somebody else
--    claimed the name; either way, silently adopting a schema full of unknown
--    objects and granting service_role everything in it is not a safe default.
do $$
declare
  v_schema text;
  v_objects bigint;
begin
  foreach v_schema in array array['admin', 'mfin', 'wforce'] loop
    if exists (select 1 from pg_namespace where nspname = v_schema) then
      select count(*) into v_objects
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
      where n.nspname = v_schema;

      if v_objects > 0 then
        raise exception
          'Schema % already exists and contains % object(s). FOUNDATION-1 creates these schemas empty; adopting a populated one is a decision, not a migration. Nothing was changed.',
          v_schema, v_objects;
      end if;
    end if;
  end loop;

  -- The schema this repository actually lives in must still be there. If it is
  -- not, this is not the database anyone thought it was.
  if not exists (select 1 from pg_namespace where nspname = 'admin') then
    raise exception 'Schema admin does not exist. This does not look like a Druthion One database. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The schemas.
-- ============================================================================
create schema if not exists admin;
create schema if not exists mfin;
create schema if not exists wforce;

comment on schema admin is
  'Platform administration: organizations, users, RBAC, the application/module/interface registry, audit trails, and reference data more than one product reads. See docs/FOUNDATION-DOMAIN-SCHEMA.md. EMPTY as of FOUNDATION-1 — objects still live in admin.';
comment on schema mfin is
  'Finance-domain canonical data and the fn_mfin_* contract functions. See docs/FOUNDATION-DOMAIN-SCHEMA.md. EMPTY as of FOUNDATION-1 — objects still live in admin.';
comment on schema wforce is
  'Workforce-domain canonical data. See docs/FOUNDATION-DOMAIN-SCHEMA.md. EMPTY as of FOUNDATION-1 — objects still live in admin.';

-- ============================================================================
-- PART 3 — Grants, mirroring what admin already has.
-- ============================================================================
-- ⚠️ USAGE IS NOT AUTHORIZATION. It lets a role name objects in the schema;
--    RLS decides what it may read. 20260908180000 exists because that
--    distinction was missed once already (service_role bypasses RLS and STILL
--    needs its own schema grant, and did not have one).
grant usage on schema admin  to anon, authenticated, service_role;
grant usage on schema mfin   to anon, authenticated, service_role;
grant usage on schema wforce to anon, authenticated, service_role;

-- ⚠️ NO BLANKET TABLE GRANT TO `authenticated`, ON PURPOSE. admin's
--    per-table grants were written one contract at a time (see
--    20260913100000's `grant select … revoke insert, update, delete` pattern),
--    and a default privilege granting `all` to `authenticated` here would mean
--    every table moved into these schemas silently arrives writable. Tables
--    bring their own grants with them when they move; new tables state theirs.
grant all on all tables     in schema admin  to service_role;
grant all on all sequences  in schema admin  to service_role;
grant all on all routines   in schema admin  to service_role;
grant all on all tables     in schema mfin   to service_role;
grant all on all sequences  in schema mfin   to service_role;
grant all on all routines   in schema mfin   to service_role;
grant all on all tables     in schema wforce to service_role;
grant all on all sequences  in schema wforce to service_role;
grant all on all routines   in schema wforce to service_role;

alter default privileges in schema admin  grant all on tables    to service_role;
alter default privileges in schema admin  grant all on sequences to service_role;
alter default privileges in schema admin  grant all on routines  to service_role;
alter default privileges in schema mfin   grant all on tables    to service_role;
alter default privileges in schema mfin   grant all on sequences to service_role;
alter default privileges in schema mfin   grant all on routines  to service_role;
alter default privileges in schema wforce grant all on tables    to service_role;
alter default privileges in schema wforce grant all on sequences to service_role;
alter default privileges in schema wforce grant all on routines  to service_role;

-- ============================================================================
-- PART 4 — Closing assertions.
-- ============================================================================
do $$
declare
  v_schema text;
  v_moved bigint;
begin
  foreach v_schema in array array['admin', 'mfin', 'wforce'] loop
    if not exists (select 1 from pg_namespace where nspname = v_schema) then
      raise exception 'POST-CONDITION FAILED: schema % was not created.', v_schema;
    end if;

    if not has_schema_privilege('authenticated', v_schema, 'usage') then
      raise exception 'POST-CONDITION FAILED: authenticated has no USAGE on %.', v_schema;
    end if;
    if not has_schema_privilege('service_role', v_schema, 'usage') then
      raise exception 'POST-CONDITION FAILED: service_role has no USAGE on %.', v_schema;
    end if;
  end loop;

  -- ⚠️ THE ASSERTION THAT MATTERS MOST: this migration moved nothing. If a
  --    later edit ever adds an `alter … set schema` to this file, this fails
  --    and says so, rather than shipping a move nobody reviewed.
  select count(*) into v_moved
  from pg_class c
  join pg_namespace n on n.oid = c.relnamespace
  where n.nspname in ('admin', 'mfin', 'wforce');

  if v_moved <> 0 then
    raise exception
      'POST-CONDITION FAILED: % object(s) are in the new schemas. FOUNDATION-1 creates them EMPTY; moving objects is a separate, tested migration (docs/FOUNDATION-DOMAIN-SCHEMA.md section 6).',
      v_moved;
  end if;
end $$;

commit;

-- PostgREST caches the schema it serves. This migration adds nothing it serves,
-- so the reload is a no-op today and a habit worth keeping.
notify pgrst, 'reload schema';

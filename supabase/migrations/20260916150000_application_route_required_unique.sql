-- Druthion One -- application.route becomes required and unique among active applications
-- (Switch Application routing-defect fix, section "Update Application create/edit behavior").
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Switch Application navigates with `if (app.route) navigateTo(app.route)` (AdminHeaderBar /
-- UserMenu) -- a null route means the switch silently does nothing but change which application
-- is active in state, which looks exactly like "the header label changed but nothing navigated".
-- application.route was nullable and unenforced; this migration makes the column NOT NULL and
-- unique among active rows, so a landing route can never silently go missing or collide again.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight -- confirms the column and reports any existing NULL/blank route before
--           touching anything, so a genuinely missing route is a decision someone makes with
--           their eyes open, not a migration that guesses one.
--   PART 2  NOT NULL. Refuses (raise exception, no partial change) if any ACTIVE application still
--           has a null or blank route -- the four applications already live (ROOT /admin, MFIN
--           /mfin, WFO00001 /wfo, DAI000001 /druthiai) all already carry one, confirmed live
--           before writing this, so this is expected to be a no-op assertion, not a real
--           blocker. An inactive application with no route is left alone (see the WHERE clause).
--   PART 3  Unique partial index on route, scoped to status = true -- an inactive/retired
--           application's slot may be reused by a new one; two ACTIVE applications may never
--           share a landing route (Switch Application would not know which to open).
--   PART 4  Closing assertions.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916150000_application_route_required_unique_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
declare
  v_missing_count int;
  v_missing_codes text;
begin
  if to_regclass('admin.application') is null then
    raise exception 'admin.application does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'application' and column_name = 'route'
  ) then
    raise exception 'admin.application.route does not exist. Nothing was changed.';
  end if;

  select count(*), string_agg(application_code, ', ' order by application_code)
    into v_missing_count, v_missing_codes
  from admin.application
  where route is null or btrim(route) = '';

  if coalesce(v_missing_count, 0) > 0 then
    raise exception 'Cannot make application.route NOT NULL: % application(s) have no route yet: %. Set a route for each (Administration -> Applications) and re-run this migration.', v_missing_count, v_missing_codes;
  end if;
end $$;

-- ============================================================================
-- PART 2 -- NOT NULL. The preflight above already guarantees this succeeds.
-- ============================================================================
alter table admin.application alter column route set not null;

comment on column admin.application.route is
  'The application''s landing route -- where Switch Application navigates (AdminHeaderBar / UserMenu: `if (app.route) navigateTo(app.route)`). Required; unique among active applications (uq_application_route_active). Distinct from application_interface.route, which is a route to one SCREEN inside an application, not the application''s own landing page.';

-- ============================================================================
-- PART 3 -- Uniqueness, active applications only.
-- ============================================================================
create unique index if not exists uq_application_route_active
  on admin.application (route)
  where status = true;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'application' and column_name = 'route' and is_nullable = 'YES'
  ) then
    raise exception 'FAIL: application.route is still nullable.';
  end if;
  if not exists (
    select 1 from pg_indexes where schemaname = 'admin' and tablename = 'application' and indexname = 'uq_application_route_active'
  ) then
    raise exception 'FAIL: uq_application_route_active was not created.';
  end if;
  raise notice 'application.route is now NOT NULL and unique among active applications (uq_application_route_active).';
end $$;

commit;

notify pgrst, 'reload schema';

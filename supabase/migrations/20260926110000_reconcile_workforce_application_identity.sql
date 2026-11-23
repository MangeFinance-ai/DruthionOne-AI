-- Druthion One — one Workforce Ops application identity, and it is `WFO`.
-- Forward-only. Rollback: supabase/rollbacks/20260926110000_reconcile_workforce_application_identity_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS — the WFO / WFO00001 defect
-- ============================================================================
-- `application_code` is NOT display-only. Three places in the frontend match on
-- it, by exact string:
--
--     src/features/wfo/wfo-navigation.service.ts:4    WFO_APPLICATION_CODE  = 'WFO'
--     src/features/mfin/services/mfin-navigation.service.ts:6  MFIN_APPLICATION_CODE = 'MFIN'
--     src/features/launcher/product-catalog.ts:32     ADMIN_APPLICATION_CODE = 'ROOT'
--
-- `buildWfoNavigation` is
--
--     applications.find((app) => app.application_code === WFO_APPLICATION_CODE)
--
-- and returns `[]` when that finds nothing — an empty Workforce sidebar, with no
-- error anywhere, for a user whose grants are perfectly correct.
--
-- ⚠️ AND THE LIVE CODE IS NOT `WFO`. The header of
--    20260916150000_application_route_required_unique.sql records the four
--    applications as confirmed live before that migration was written:
--
--        ROOT /admin, MFIN /mfin, WFO00001 /wfo, DAI000001 /druthiai
--
-- So two of the three hardcoded codes match live and one does not. Workforce Ops
-- is registered, granted, and invisible.
--
-- ⚠️ AND THE EXISTING MIGRATION MAKES IT WORSE, NOT BETTER.
--    20260916142000_register_workforce_ops_navigation.sql contains:
--
--        insert into admin.application (…, application_code, …, route, …)
--        select null, 'WFO', …, '/wfo', …
--        where not exists (select 1 from admin.application where application_code = 'WFO');
--
--    Against a database that already holds WFO00001 at /wfo, that inserts a
--    SECOND application at the same route — and 20260916150000's PART 3 adds a
--    unique partial index on `route` among active applications, so the two
--    migrations cannot both succeed in that order. One of them fails, or the
--    database ends up with two Workforce applications and the modules,
--    interfaces and grants split between them.
--
-- ============================================================================
-- WHY RENAME RATHER THAN INSERT
-- ============================================================================
-- The row that exists carries the `application_id` that every
-- `application_module`, `application_interface`, `organization_application`,
-- `user_role` and `role_interface_privilege` row for Workforce already points
-- at. Renaming its CODE keeps every one of those FKs intact and is one UPDATE
-- of one column. Inserting a fresh `WFO` row would orphan all of it and leave
-- somebody to re-point grants by hand.
--
-- ⚠️ THE ROW IS FOUND BY ROUTE, NOT BY THE STRING `WFO00001`. `/wfo` is what the
--    frontend navigates to and what 20260916150000 made unique among active
--    applications, so it identifies exactly one row. Hardcoding `WFO00001` would
--    silently no-op against a database where somebody typed `WFO0001`.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — the table, the column, and exactly one active
--           application at /wfo.
--   PART 2  Reconcile, or refuse. Four states, three of them refuse.
--   PART 3  Closing assertions.
--
-- Schema: admin. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.application') is null then
    raise exception 'admin.application does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'application' and column_name = 'route'
  ) then
    raise exception 'admin.application.route does not exist. Run 20260916150000 first. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — Reconcile, or refuse.
-- ============================================================================
do $$
declare
  v_route      constant text := '/wfo';
  v_code       constant text := 'WFO';
  v_at_route   bigint;
  v_target_id  bigint;
  v_target_code text;
  v_holder_id  bigint;
begin
  select count(*) into v_at_route
  from admin.application
  where route = v_route and status = true;

  -- STATE 1 — Workforce is not registered at all.
  if v_at_route = 0 then
    raise exception
      'No active application is registered at %. Workforce Ops has not been registered yet; run 20260916142000_register_workforce_ops_navigation.sql first. Nothing was changed.',
      v_route;
  end if;

  -- STATE 2 — two applications share the route. This is the state the two
  -- existing migrations produce together, and it is NOT safely resolvable here:
  -- deciding which subtree keeps the modules, interfaces and grants is a
  -- decision about live data, not a rename.
  if v_at_route > 1 then
    raise exception
      'Found % active applications at %. Their modules, interfaces and grants are split between two application_ids and merging them is a data decision, not a migration. See docs/FOUNDATION-ISSUES.md. Nothing was changed.',
      v_at_route, v_route;
  end if;

  select application_id, application_code
    into v_target_id, v_target_code
  from admin.application
  where route = v_route and status = true;

  -- STATE 3 — already reconciled.
  if v_target_code = v_code then
    raise notice 'Workforce application at % already has code %. Nothing to do.', v_route, v_code;
    return;
  end if;

  -- ⚠️ THE CODE MAY ALREADY BE TAKEN BY A DIFFERENT ROW — an inactive leftover,
  --    or a second registration. `application_code` is unique, so the UPDATE
  --    would fail anyway; failing HERE says which row is in the way.
  select application_id into v_holder_id
  from admin.application
  where application_code = v_code and application_id <> v_target_id;

  if v_holder_id is not null then
    raise exception
      'Cannot rename application % (id %) to %: application_id % already holds that code. Retire or re-code that row first. Nothing was changed.',
      v_target_code, v_target_id, v_code, v_holder_id;
  end if;

  -- STATE 4 — the reconciliation itself.
  update admin.application
  set application_code = v_code,
      updated_at = now()
  where application_id = v_target_id;

  raise notice 'Workforce application id % renamed from % to %.', v_target_id, v_target_code, v_code;
end $$;

-- ============================================================================
-- PART 3 — Closing assertions.
-- ============================================================================
do $$
declare
  v_count bigint;
  v_route text;
begin
  select count(*) into v_count
  from admin.application
  where application_code = 'WFO';

  if v_count <> 1 then
    raise exception 'POST-CONDITION FAILED: % application(s) carry the code WFO; the frontend matches exactly one.', v_count;
  end if;

  select route into v_route
  from admin.application
  where application_code = 'WFO';

  if v_route is distinct from '/wfo' then
    raise exception 'POST-CONDITION FAILED: the WFO application''s route is %, not /wfo.', coalesce(v_route, '<null>');
  end if;

  -- ⚠️ THE OTHER TWO HARDCODED CODES ARE CHECKED TOO, AND ONLY WARNED ABOUT.
  --    A database missing ROOT or MFIN is a different problem from this one and
  --    this migration must not refuse to fix Workforce because of it — but
  --    nobody should find out about it from an empty launcher either.
  if not exists (select 1 from admin.application where application_code = 'ROOT') then
    raise warning 'No application carries the code ROOT. src/features/launcher/product-catalog.ts matches on it; Administration will not appear in the launcher.';
  end if;
  if not exists (select 1 from admin.application where application_code = 'MFIN') then
    raise warning 'No application carries the code MFIN. src/features/mfin/services/mfin-navigation.service.ts matches on it; MFIN will not appear in the launcher. docs/SYSTEM-ACCOUNT-AND-ROLE-NAMING.md claims the live code is MFIN01 — if that is true, this is the same defect as WFO and needs the same fix.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

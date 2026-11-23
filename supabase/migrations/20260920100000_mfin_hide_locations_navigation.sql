begin;

-- ============================================================================
-- 20260920100000_mfin_hide_locations_navigation
--
-- Removes `MFIN_ADM_LOCATION` ("Locations") from the MFIN sidebar, as the
-- go-live brief requires: *"REMOVE Locations from MFIN navigation."*
--
-- ============================================================================
-- ⚠️ READ THIS BEFORE ASSUMING THIS IS A DE-DUPLICATION.
-- ============================================================================
--
-- The brief frames the removal as deleting "duplicate LOCATION MANAGEMENT from
-- MFIN". The two screens are NOT the same thing, and this file hides one of
-- them anyway because the instruction is explicit. Stating the difference here
-- so the decision can be reversed in one line if it was made on the assumption
-- that they overlap:
--
--   Administration → Locations   country / state / city, the shared GEOGRAPHY
--   (`/admin/locations`)         reference data. Registered by 20260911130000,
--                                consolidated onto one page by 20260916110000.
--
--   MFIN → Locations             `admin.organization_location` — the
--   (`/mfin/administration/      tenant's own OPERATING LOCATIONS, with
--    locations`)                 location_code, location_name, location_type,
--                                parent_location_id and its own geography FKs.
--                                Registered by 20260912100000.
--
-- One is a global reference list; the other is tenant master data that happens
-- to share a word. Nothing reads one through the other, and `LOCATION_DESCRIPTOR`
-- in `mfin-admin-descriptors.ts` points at `organization_location` alone.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE DOES NOT DO
-- ============================================================================
--
--   · It does NOT delete the `MFIN_ADM_LOCATION` interface row. The row is the
--     authorization boundary for `organization_location` — four RLS policies in
--     20260913100000 (lines 539-559) are written against that interface code.
--     Deleting it would make the table unreadable AND unwritable for everyone,
--     which is a data-access change wearing the costume of a menu tweak.
--   · It does NOT drop a grant, a role assignment or a privilege. Anyone who
--     could administer operating locations still can, through the route, which
--     still resolves.
--   · It does NOT touch `organization_location`, any geography table, or
--     anything Administration owns.
--
-- It sets `is_navigable = false`. That is the one field that decides whether an
-- interface offers itself as a destination, and it is what 20260916110000 used
-- for exactly this purpose on COUNTRIES / STATES / CITIES.
--
-- ⚠️ THE FRONTEND SIDE IS SEPARATE AND IS NOT NEEDED. MFIN navigation is built
--    from `application_interface` rows by `mfin-navigation.service.ts`, unlike
--    the Administration sidebar which resolves its paths through the frontend
--    `ADMIN_INTERFACE_REGISTRY`. So this migration alone removes the entry, and
--    no code change accompanies it — which also means the two halves cannot get
--    out of step the way the Administration change could.
--
-- Re-runnable. Rollback:
--   supabase/rollbacks/20260920100000_mfin_hide_locations_navigation_rollback.sql
-- ============================================================================

do $$
declare
  v_application_id bigint;
  v_module_id      bigint;
  v_interface_id   bigint;
  v_was_navigable  boolean;
begin
  select application_id into strict v_application_id
  from admin.application
  where application_code = 'MFIN' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;

  select interface_id, is_navigable into strict v_interface_id, v_was_navigable
  from admin.application_interface
  where application_id = v_application_id
    and module_id = v_module_id
    and interface_code = 'MFIN_ADM_LOCATION';

  if v_was_navigable is not true then
    raise notice 'MFIN_ADM_LOCATION is already non-navigable: this migration is a no-op.';
  end if;

  update admin.application_interface
  set is_navigable = false
  where interface_id = v_interface_id;

  -- ⚠️ The row, the route and the component key are all left intact. The page
  --    remains reachable at its URL for anyone entitled to it; it simply stops
  --    advertising itself in the sidebar.
  raise notice
    'MFIN "Locations" (MFIN_ADM_LOCATION) is no longer navigable. The interface row, its route, its '
    'component key and its four RLS policies on organization_location are unchanged.';
end $$;

-- ============================================================================
-- Closing assertions.
-- ============================================================================
do $$
declare
  v_navigable  boolean;
  v_route      text;
  v_component  text;
  v_status     boolean;
  v_policies   int;
  v_siblings   int;
begin
  select i.is_navigable, i.route, i.component_key, i.status
    into v_navigable, v_route, v_component, v_status
  from admin.application_interface i
  join admin.application a on a.application_id = i.application_id
  join admin.application_module m on m.module_id = i.module_id
  where a.application_code = 'MFIN' and m.module_code = 'MFIN_ADMIN'
    and i.interface_code = 'MFIN_ADM_LOCATION';

  if v_navigable is not false then
    raise exception 'FAIL: MFIN_ADM_LOCATION is still navigable.';
  end if;

  -- The three things that prove this was a menu change and not an access change.
  if v_route is null or v_component is null then
    raise exception
      'FAIL: the route or component_key was cleared. This file hides a menu entry; it does not '
      'unregister a page. route=%, component_key=%', coalesce(v_route,'<null>'), coalesce(v_component,'<null>');
  end if;
  if v_status is not true then
    raise exception 'FAIL: the interface row was disabled. It is still the authorization boundary for organization_location.';
  end if;

  select count(*) into v_policies from pg_policies
  where schemaname = 'admin' and tablename = 'organization_location';
  if v_policies = 0 then
    raise exception 'FAIL: organization_location has no RLS policy left. 20260913100000 wrote four.';
  end if;

  -- ⚠️ AND NO OTHER MFIN PAGE LOST ITS MENU ENTRY. A `where interface_code like
  --    'MFIN_ADM_%'` typo here would empty the whole Administration menu, and
  --    the only symptom would be a shorter sidebar.
  select count(*) into v_siblings
  from admin.application_interface i
  join admin.application a on a.application_id = i.application_id
  join admin.application_module m on m.module_id = i.module_id
  where a.application_code = 'MFIN' and m.module_code = 'MFIN_ADMIN'
    and i.interface_type = 'PAGE' and i.is_navigable is true;
  if v_siblings < 10 then
    raise exception
      'FAIL: only % navigable MFIN Administration page(s) remain; 20260912100000 registers fourteen '
      'and this file hides exactly one.', v_siblings;
  end if;

  raise notice 'Verified: one menu entry hidden, % navigable MFIN Administration pages remain, % policies intact on organization_location.',
    v_siblings, v_policies;
end $$;

commit;

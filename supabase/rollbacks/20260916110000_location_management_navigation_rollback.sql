begin;

-- ============================================================================
-- ROLLBACK for 20260916110000_location_management_navigation
--
-- Restores the navigation shape this migration changed: LOCATIONS goes back to
-- being a non-navigable GROUP, and COUNTRIES / STATES / CITIES go back to being
-- navigable pages under it.
--
-- ============================================================================
-- ⚠️ IT DELETES NO RBAC ROW. THAT IS THE WHOLE POINT OF THIS FILE.
-- ============================================================================
--
-- The earlier version of this rollback ran two unconditional deletes:
--
--     delete from admin.user_role
--      where ur.interface_id = v_locations_id;
--
--     delete from admin.role_interface_privilege
--      where rip.interface_id = v_locations_id
--        and rip.privilege_id = v_read_privilege_id and rip.effect = 'ALLOW';
--
-- and justified them on the grounds that "no role grant or user assignment on
-- LOCATIONS predates this migration". That is TRUE of the state the forward
-- migration found, and FALSE of the state a rollback actually meets: once the
-- Location Management page has been live, an administrator can have granted
-- LOCATIONS access through the Access Control screen, and those rows are
-- indistinguishable from the migration's own.
--
-- ⚠️ MEASURED, NOT ARGUED. On the disposable PostgreSQL 16 harness: the forward
--    migration inserted 2 grants; an administrator then added 1 more plus a
--    user assignment; the old rollback deleted 3 grants and every assignment.
--    It destroyed RBAC state a person had created, with no record of what it
--    removed and no way to put it back.
--
-- ============================================================================
-- WHY THERE IS NO PERFECTLY REVERSIBLE VERSION
-- ============================================================================
--
-- Reversing the inserts exactly would need to know WHICH rows this migration
-- wrote. `role_interface_privilege` and `user_role` carry no provenance: no
-- created_by, no created_at, no source column. Three options were considered:
--
--   1. RE-DERIVE the forward migration's own SELECT and delete what it returns.
--      Catches the case where an administrator granted LOCATIONS to a role with
--      no legacy geography grant -- but a role that DOES hold one produces a row
--      identical to the migration's, and re-derivation deletes the
--      administrator's. It narrows the defect without removing it.
--
--   2. RECORD the inserted rows, as `20260915090000` does with
--      `acl_restore_point`. That table is keyed
--      `(migration, table_name, grantee, privilege)` and holds POSTGRESQL table
--      grants read from `relacl` -- there is nowhere in it for a
--      (role_id, user_id, interface_id) triple. Using it would mean widening a
--      shared table for an unrelated purpose, and adding provenance columns to
--      `role_interface_privilege` / `user_role` would change access-control
--      schema that nothing else in this repository asks for.
--
--   3. DELETE NOTHING. Reverse the navigation, leave the access rows, say so.
--
-- ⚠️ OPTION 3, AND THE TRADEOFF IS DELIBERATE: this rollback is not perfectly
--    reversible. It leaves LOCATIONS access rows behind. That is the safe
--    direction of error, because the two failure modes are not symmetrical --
--    a leftover grant is visible in the Access Control screen and removable in
--    one click, while a deleted grant is silent, and the administrator who set
--    it up is the last person who would think to check.
--
-- ⚠️ AND WHAT IT LEAVES BEHIND GRANTS NOTHING. After this file runs, LOCATIONS
--    is a GROUP with `route` null, and `ADMIN_INTERFACE_REGISTRY` gives it no
--    path either, so it is not a destination. A principal holding a leftover
--    LOCATIONS/READ sees COUNTRIES / STATES / CITIES nested under a "Locations"
--    heading instead of at the top level -- the same pages, behind the same
--    per-table grants. Even if the FRONTEND is not rolled back alongside this
--    file, `LocationManagementPage` gates every tab on COUNTRIES / STATES /
--    CITIES READ independently, so a leftover LOCATIONS/READ with no geography
--    grant renders an empty page and reads no row.
--
-- The closing assertions PROVE no row was deleted rather than promising it, and
-- PART 4 prints what was left so the operator can review it deliberately.
--
-- Re-runnable: every statement is an idempotent UPDATE.
-- ============================================================================

-- ============================================================================
-- PART 1 -- PREFLIGHT, and the photograph the assertions are measured against.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_locations_id bigint;
begin
  select application_id into strict v_application_id
  from admin.application
  where application_code = 'ROOT' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;

  select interface_id into strict v_locations_id
  from admin.application_interface
  where application_id = v_application_id
    and module_id = v_module_id
    and interface_code = 'LOCATIONS';

  -- Report rather than refuse. A rollback run over the already-rolled-back
  -- state must be a no-op, not an error -- that is what makes it re-runnable.
  if exists (
    select 1 from admin.application_interface
    where interface_id = v_locations_id and interface_type = 'GROUP'
  ) then
    raise notice 'LOCATIONS is already a GROUP: this rollback is a no-op.';
  end if;
end $$;

drop table if exists pg_temp.tmp_location_rollback_before;
create temporary table pg_temp.tmp_location_rollback_before as
select
  (select count(*) from admin.role_interface_privilege rip
    join admin.application_interface i on i.interface_id = rip.interface_id
   where i.interface_code = 'LOCATIONS')                                    as loc_grants_before,
  (select count(*) from admin.user_role ur
    join admin.application_interface i on i.interface_id = ur.interface_id
   where i.interface_code = 'LOCATIONS')                                    as loc_assignments_before,
  (select count(*) from admin.role_interface_privilege)             as all_grants_before,
  (select count(*) from admin.user_role)                            as all_assignments_before;

-- ============================================================================
-- PART 2 -- The change. Navigation shape only.
--
-- The pre-migration values are not guessed: they are what
-- 20260911130000_organization_applications_and_locations.sql registers, and
-- 20260911131000_order_administration_navigation.sql orders at 70.
--
-- ⚠️ `display_order` IS NOT RESTORED BECAUSE IT WAS NEVER CHANGED. The forward
--    migration writes `display_order = 70`, which is the value 20260911131000
--    already wrote. Re-asserting it here would imply this file knows an earlier
--    value that it does not.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_locations_id bigint;
begin
  select application_id into strict v_application_id
  from admin.application
  where application_code = 'ROOT' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;

  select interface_id into strict v_locations_id
  from admin.application_interface
  where application_id = v_application_id
    and module_id = v_module_id
    and interface_code = 'LOCATIONS';

  update admin.application_interface
  set interface_type        = 'GROUP',
      route                 = null,
      component_key         = null,
      is_navigable          = true,
      interface_name        = 'Locations',
      interface_description = 'Manage countries, states, and cities.',
      parent_interface_id   = null,
      status                = true
  where interface_id = v_locations_id;

  -- Back to being navigable destinations of their own, under LOCATIONS.
  update admin.application_interface
  set parent_interface_id = v_locations_id,
      is_navigable        = true
  where application_id = v_application_id
    and module_id = v_module_id
    and interface_code in ('COUNTRIES', 'STATES', 'CITIES');
end $$;

-- ============================================================================
-- PART 3 -- Closing assertions. Prove what changed, and prove what did NOT.
-- ============================================================================
do $$
declare
  v_locations_id  bigint;
  v_type          text;
  v_route         text;
  v_non_navigable int;
  v_orphaned      int;
  b               record;
  v_loc_grants      bigint;
  v_loc_assignments bigint;
  v_all_grants      bigint;
  v_all_assignments bigint;
begin
  select i.interface_id, i.interface_type, i.route into v_locations_id, v_type, v_route
  from admin.application_interface i
  join admin.application a on a.application_id = i.application_id
  join admin.application_module m on m.module_id = i.module_id
  where a.application_code = 'ROOT' and m.module_code = 'ADMIN'
    and i.interface_code = 'LOCATIONS';

  -- 3a. The navigation shape is back.
  if v_type is distinct from 'GROUP' then
    raise exception 'FAIL: LOCATIONS is % after rollback, expected GROUP.', coalesce(v_type, '<null>');
  end if;
  if v_route is not null then
    raise exception 'FAIL: LOCATIONS still carries route %, expected null.', v_route;
  end if;

  select count(*) into v_non_navigable
  from admin.application_interface
  where interface_code in ('COUNTRIES', 'STATES', 'CITIES')
    and parent_interface_id = v_locations_id
    and is_navigable is not true;
  if v_non_navigable <> 0 then
    raise exception 'FAIL: % geography interface(s) are still non-navigable after rollback.', v_non_navigable;
  end if;

  select count(*) into v_orphaned
  from admin.application_interface
  where interface_code in ('COUNTRIES', 'STATES', 'CITIES')
    and parent_interface_id is distinct from v_locations_id;
  if v_orphaned <> 0 then
    raise exception 'FAIL: % geography interface(s) are not parented to LOCATIONS.', v_orphaned;
  end if;

  -- 3b. ⚠️ NOT ONE RBAC ROW WAS DELETED -- THE ASSERTION THIS FILE EXISTS FOR.
  --     Counted on both sides: the LOCATIONS rows specifically, and the whole
  --     tables, so a delete that missed the join is caught too.
  select * into b from pg_temp.tmp_location_rollback_before;

  select count(*) into v_loc_grants
  from admin.role_interface_privilege rip
  join admin.application_interface i on i.interface_id = rip.interface_id
  where i.interface_code = 'LOCATIONS';

  select count(*) into v_loc_assignments
  from admin.user_role ur
  join admin.application_interface i on i.interface_id = ur.interface_id
  where i.interface_code = 'LOCATIONS';

  select count(*) into v_all_grants      from admin.role_interface_privilege;
  select count(*) into v_all_assignments from admin.user_role;

  if v_loc_grants <> b.loc_grants_before or v_loc_assignments <> b.loc_assignments_before
     or v_all_grants <> b.all_grants_before or v_all_assignments <> b.all_assignments_before then
    raise exception
      E'FAIL: this rollback changed access-control rows. It must change none.\n'
      'LOCATIONS grants % -> %, LOCATIONS assignments % -> %, all grants % -> %, all assignments % -> %',
      b.loc_grants_before, v_loc_grants, b.loc_assignments_before, v_loc_assignments,
      b.all_grants_before, v_all_grants, b.all_assignments_before, v_all_assignments;
  end if;

  -- PART 4 -- Say what was left, so it is reviewed rather than discovered.
  if v_loc_grants > 0 or v_loc_assignments > 0 then
    raise notice
      E'Rolled back the navigation. % LOCATIONS grant(s) and % assignment(s) were LEFT IN PLACE.\n'
      'They are deliberately not deleted: these tables carry no provenance, so this file cannot tell '
      'a row it created from one an administrator created afterwards, and deleting a real grant is '
      'the worse error. LOCATIONS is a non-navigable GROUP again, so they confer no destination. '
      'To review them:\n'
      '  select r.role_code, p.privilege_code from admin.role_interface_privilege rip\n'
      '    join admin.role r on r.role_id = rip.role_id\n'
      '    join admin.privilege p on p.privilege_id = rip.privilege_id\n'
      '    join admin.application_interface i on i.interface_id = rip.interface_id\n'
      '   where i.interface_code = ''LOCATIONS'';',
      v_loc_grants, v_loc_assignments;
  else
    raise notice 'Rolled back the navigation. No LOCATIONS grant or assignment exists to leave behind.';
  end if;
end $$;

commit;

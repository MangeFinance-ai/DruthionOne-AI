begin;

-- ============================================================================
-- ROLLBACK for 20260920100000_mfin_hide_locations_navigation
--
-- Puts MFIN → Locations back in the sidebar by restoring `is_navigable = true`,
-- which is the value 20260912100000 registered it with.
--
-- ⚠️ IT DELETES NOTHING AND GRANTS NOTHING. The forward migration changed one
--    boolean on one row; this changes it back. No grant, no assignment, no
--    policy, no route and no row is touched — because none was touched going
--    forward either. This is the whole reason the forward migration hid the
--    entry instead of deleting the interface: the reversal is a boolean, not a
--    reconstruction of access-control state that cannot be reconstructed.
--
-- Re-runnable.
-- ============================================================================

drop table if exists pg_temp.tmp_mfin_locations_rb_before;
create temporary table pg_temp.tmp_mfin_locations_rb_before as
select
  (select count(*) from admin.application_interface)                  as interfaces_before,
  (select count(*) from admin.role_interface_privilege)               as grants_before,
  (select count(*) from admin.user_role)                              as assignments_before,
  (select count(*) from pg_policies
    where schemaname = 'admin' and tablename = 'organization_location') as policies_before;

do $$
declare
  v_application_id bigint;
  v_module_id      bigint;
  v_interface_id   bigint;
  v_navigable      boolean;
begin
  select application_id into strict v_application_id
  from admin.application
  where application_code = 'MFIN' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;

  select interface_id, is_navigable into strict v_interface_id, v_navigable
  from admin.application_interface
  where application_id = v_application_id
    and module_id = v_module_id
    and interface_code = 'MFIN_ADM_LOCATION';

  if v_navigable is true then
    raise notice 'MFIN_ADM_LOCATION is already navigable: this rollback is a no-op.';
  end if;

  update admin.application_interface
  set is_navigable = true
  where interface_id = v_interface_id;
end $$;

-- ============================================================================
-- Closing assertions.
-- ============================================================================
do $$
declare
  v_navigable boolean;
  b record;
  v_interfaces bigint; v_grants bigint; v_assignments bigint; v_policies bigint;
begin
  select i.is_navigable into v_navigable
  from admin.application_interface i
  join admin.application a on a.application_id = i.application_id
  join admin.application_module m on m.module_id = i.module_id
  where a.application_code = 'MFIN' and m.module_code = 'MFIN_ADMIN'
    and i.interface_code = 'MFIN_ADM_LOCATION';

  if v_navigable is not true then
    raise exception 'FAIL: MFIN_ADM_LOCATION is still not navigable after rollback.';
  end if;

  select * into b from pg_temp.tmp_mfin_locations_rb_before;
  select count(*) into v_interfaces  from admin.application_interface;
  select count(*) into v_grants      from admin.role_interface_privilege;
  select count(*) into v_assignments from admin.user_role;
  select count(*) into v_policies    from pg_policies
   where schemaname = 'admin' and tablename = 'organization_location';

  if v_interfaces <> b.interfaces_before or v_grants <> b.grants_before
     or v_assignments <> b.assignments_before or v_policies <> b.policies_before then
    raise exception
      E'FAIL: this rollback changed rows it does not own.\n'
      'interfaces % -> %, grants % -> %, assignments % -> %, policies % -> %',
      b.interfaces_before, v_interfaces, b.grants_before, v_grants,
      b.assignments_before, v_assignments, b.policies_before, v_policies;
  end if;

  raise notice 'Rolled back: MFIN "Locations" is navigable again; no grant, assignment, interface or policy changed.';
end $$;

commit;

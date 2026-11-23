begin;

-- MF-011: Countries, States and Cities are still three tables and three CRUD
-- permission boundaries. This migration changes only the platform entry point:
-- LOCATIONS becomes the one page in the sidebar, while the old interfaces keep
-- authorizing their own table operations.
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_locations_id bigint;
  v_read_privilege_id bigint;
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

  select privilege_id into strict v_read_privilege_id
  from admin.privilege
  where privilege_code = 'READ';

  -- A role gets page access only where it already granted READ (or FULL_ACCESS)
  -- on at least one legacy geography interface. No CREATE/UPDATE/DELETE grant
  -- is copied: those operations remain checked against COUNTRIES/STATES/CITIES.
  insert into admin.role_interface_privilege
    (role_id, interface_id, privilege_id, effect, status)
  select distinct legacy.role_id, v_locations_id, v_read_privilege_id, 'ALLOW', true
  from admin.role_interface_privilege legacy
  join admin.application_interface legacy_interface
    on legacy_interface.interface_id = legacy.interface_id
  join admin.privilege legacy_privilege
    on legacy_privilege.privilege_id = legacy.privilege_id
  where legacy.status = true
    and legacy.effect = 'ALLOW'
    and legacy_interface.application_id = v_application_id
    and legacy_interface.module_id = v_module_id
    and legacy_interface.interface_code in ('COUNTRIES', 'STATES', 'CITIES')
    and legacy_privilege.privilege_code in ('READ', 'FULL_ACCESS')
    and not exists (
      select 1 from admin.role_interface_privilege existing
      where existing.role_id = legacy.role_id
        and existing.interface_id = v_locations_id
        and existing.privilege_id = v_read_privilege_id
    );

  -- user_role is per interface. Mirror an active legacy location assignment so
  -- existing users can reach the replacement page without a manual re-grant.
  insert into admin.user_role
    (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select distinct ur.user_id, ur.role_id, ur.organization_id,
    v_application_id, v_module_id, v_locations_id, true
  from admin.user_role ur
  join admin.application_interface legacy_interface
    on legacy_interface.interface_id = ur.interface_id
  where ur.status = true
    and legacy_interface.application_id = v_application_id
    and legacy_interface.module_id = v_module_id
    and legacy_interface.interface_code in ('COUNTRIES', 'STATES', 'CITIES')
    and not exists (
      select 1 from admin.user_role existing
      where existing.user_id = ur.user_id
        and existing.role_id = ur.role_id
        and existing.organization_id = ur.organization_id
        and existing.interface_id = v_locations_id
    );

  update admin.application_interface
  set parent_interface_id = null,
      interface_name = 'Locations',
      interface_description = 'Manage the country, state, and city hierarchy.',
      interface_type = 'PAGE',
      route = null,
      component_key = null,
      is_navigable = true,
      display_order = 70,
      status = true
  where interface_id = v_locations_id;

  -- Retained as authorization boundaries and legacy deep links, but deliberately
  -- no longer offered as separate navigation destinations.
  update admin.application_interface
  set parent_interface_id = v_locations_id,
      is_navigable = false
  where application_id = v_application_id
    and module_id = v_module_id
    and interface_code in ('COUNTRIES', 'STATES', 'CITIES');
end $$;

commit;

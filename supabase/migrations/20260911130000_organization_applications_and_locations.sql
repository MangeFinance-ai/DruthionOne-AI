begin;

-- One provisioning row per organization/application pair.
do $$
begin
  if exists (
    select 1 from admin.organization_application
    group by organization_id, application_id having count(*) > 1
  ) then
    raise exception 'Duplicate organization/application rows already exist; resolve them before applying this migration.';
  end if;
end $$;

create unique index if not exists organization_application_organization_application_key
  on admin.organization_application (organization_id, application_id);

-- Both changes involved in choosing a default run in this single transaction.
create or replace function admin.fn_save_organization_application(
  p_organization_application_id uuid,
  p_organization_id bigint,
  p_application_id bigint,
  p_status boolean,
  p_is_default boolean,
  p_provisioned_at timestamptz,
  p_launch_settings jsonb
)
returns setof admin.organization_application
language plpgsql
security invoker
set search_path = admin, pg_temp
as $$
declare
  v_id uuid;
  v_existing admin.organization_application%rowtype;
  v_default boolean := coalesce(p_is_default, false) and coalesce(p_status, true);
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_organization_id is null or p_application_id is null then raise exception 'Organization and application are required.'; end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then raise exception 'Organization does not exist.'; end if;
  if not exists (select 1 from admin.application where application_id = p_application_id) then raise exception 'Application does not exist.'; end if;

  perform pg_advisory_xact_lock(p_organization_id);

  if p_organization_application_id is null then
    if exists (select 1 from admin.organization_application where organization_id = p_organization_id and application_id = p_application_id) then
      raise exception 'This organization already has that application.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and status = true and is_default = true;
    end if;
    insert into admin.organization_application
      (organization_id, application_id, status, provisioned_at, provisioned_by, is_default, launch_settings, created_by, updated_by)
    values
      (p_organization_id, p_application_id, coalesce(p_status, true), coalesce(p_provisioned_at, now()), auth.uid(), v_default, coalesce(p_launch_settings, '{}'::jsonb), auth.uid(), auth.uid())
    returning organization_application_id into v_id;
  else
    select * into v_existing from admin.organization_application where organization_application_id = p_organization_application_id for update;
    if not found then raise exception 'Organization application does not exist.'; end if;
    if v_existing.organization_id <> p_organization_id or v_existing.application_id <> p_application_id then
      raise exception 'Organization and application cannot be changed after provisioning.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and organization_application_id <> p_organization_application_id and status = true and is_default = true;
    end if;
    update admin.organization_application
    set status = coalesce(p_status, true), is_default = v_default,
        launch_settings = coalesce(p_launch_settings, launch_settings), updated_at = now(), updated_by = auth.uid()
    where organization_application_id = p_organization_application_id;
    v_id := p_organization_application_id;
  end if;

  return query select * from admin.organization_application where organization_application_id = v_id;
end;
$$;

revoke all on function admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) from public, anon;
grant execute on function admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) to authenticated;

-- Resolve Administration by stable codes, then register/converge both interfaces.
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_locations_id bigint;
begin
  select application_id into strict v_application_id
  from admin.application where application_code = 'ROOT' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
     interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, null, 'LOCATIONS', 'Locations', 'Manage countries, states, and cities.',
         'GROUP', null, null, true, 70, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id and interface_code = 'LOCATIONS'
  );

  update admin.application_interface
  set interface_name = 'Locations', interface_description = 'Manage countries, states, and cities.',
      interface_type = 'GROUP', route = null, component_key = null, is_navigable = true, display_order = 70, status = true
  where application_id = v_application_id and module_id = v_module_id and interface_code = 'LOCATIONS';

  select interface_id into strict v_locations_id
  from admin.application_interface
  where application_id = v_application_id and module_id = v_module_id and interface_code = 'LOCATIONS';

  update admin.application_interface
  set parent_interface_id = v_locations_id,
      display_order = case interface_code when 'COUNTRIES' then 10 when 'STATES' then 20 when 'CITIES' then 30 end,
      is_navigable = true
  where application_id = v_application_id and module_id = v_module_id
    and interface_code in ('COUNTRIES', 'STATES', 'CITIES');

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
     interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, null, 'ORGANIZATION_APPLICATIONS', 'Organization Applications',
         'Manage applications provisioned to organizations', 'PAGE', '/admin/organization-applications',
         'admin.organization_applications', true, 30, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id and interface_code = 'ORGANIZATION_APPLICATIONS'
  );

  update admin.application_interface
  set parent_interface_id = null, interface_name = 'Organization Applications',
      interface_description = 'Manage applications provisioned to organizations', interface_type = 'PAGE',
      route = '/admin/organization-applications', component_key = 'admin.organization_applications',
      is_navigable = true, display_order = 30, status = true
  where application_id = v_application_id and module_id = v_module_id and interface_code = 'ORGANIZATION_APPLICATIONS';

  update admin.application_interface
  set display_order = case interface_code
    when 'ORGANIZATIONS' then 10 when 'APPLICATIONS' then 20 when 'APPLICATION_MODULES' then 40
    when 'APPLICATION_INTERFACES' then 50 when 'APP_USERS' then 60 else display_order end
  where application_id = v_application_id and module_id = v_module_id
    and interface_code in ('ORGANIZATIONS', 'APPLICATIONS', 'APPLICATION_MODULES', 'APPLICATION_INTERFACES', 'APP_USERS');
end $$;

commit;

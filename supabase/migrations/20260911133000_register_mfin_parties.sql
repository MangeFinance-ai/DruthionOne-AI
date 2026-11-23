-- Register Customer and Vendor administration in MFIN and secure their master tables.
-- Idempotent; paired rollback: 20260911133000_register_mfin_parties_rollback.sql
begin;

do $$
declare
  v_app_id bigint;
  v_module_id bigint;
begin
  select application_id into strict v_app_id
  from admin.application
  where application_code = 'MFIN' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_app_id and module_code = 'ADMIN' and status = true;

  if exists (
    select 1 from admin.application_interface
    where application_id = v_app_id
      and interface_code in ('CUSTOMERS', 'VENDORS')
      and module_id <> v_module_id
  ) then
    raise exception 'CUSTOMERS or VENDORS already exists under an unexpected MFIN module.';
  end if;
end $$;

create temporary table tmp_mfin_parties (
  interface_code text primary key,
  interface_name text not null,
  interface_description text not null,
  route text not null,
  component_key text not null,
  display_order integer not null
) on commit drop;

insert into tmp_mfin_parties values
  ('CUSTOMERS', 'Customers', 'Manage customer master data.', '/mfin/admin/customers', 'mfin.admin.customers', 10),
  ('VENDORS', 'Vendors', 'Manage vendor master data.', '/mfin/admin/vendors', 'mfin.admin.vendors', 20);

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name,
   interface_description, interface_type, route, component_key, is_navigable, display_order, status)
select app.application_id, module.module_id, null, expected.interface_code,
       expected.interface_name, expected.interface_description, 'PAGE', expected.route,
       expected.component_key, true, expected.display_order, true
from tmp_mfin_parties expected
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module module
  on module.application_id = app.application_id and module.module_code = 'ADMIN' and module.status = true
where not exists (
  select 1 from admin.application_interface existing
  where existing.application_id = app.application_id
    and existing.module_id = module.module_id
    and existing.interface_code = expected.interface_code
);

update admin.application_interface interface
set interface_name = expected.interface_name,
    interface_description = expected.interface_description,
    interface_type = 'PAGE',
    route = expected.route,
    component_key = expected.component_key,
    is_navigable = true,
    display_order = expected.display_order,
    status = true,
    updated_at = now()
from tmp_mfin_parties expected
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module module
  on module.application_id = app.application_id and module.module_code = 'ADMIN' and module.status = true
where interface.application_id = app.application_id
  and interface.module_id = module.module_id
  and interface.interface_code = expected.interface_code;

-- Make Administration the first MFIN module, so FINADMIN enters its first permitted screen.
update admin.application_module module
set display_order = case module.module_code
  when 'ADMIN' then 10 when 'MIN00001' then 20 when 'MOUT00001' then 30 when 'COA' then 40
  else module.display_order end,
  is_navigable = true,
  updated_at = now()
from admin.application app
where module.application_id = app.application_id
  and app.application_code = 'MFIN'
  and module.module_code in ('ADMIN', 'MIN00001', 'MOUT00001', 'COA');

-- FINADMIN owns both screens through the normal role/privilege model.
insert into admin.role_interface_privilege
  (role_id, interface_id, privilege_id, effect, status)
select role.role_id, interface.interface_id, privilege.privilege_id, 'ALLOW', true
from tmp_mfin_parties expected
join admin.application app on app.application_code = 'MFIN' and app.status = true
join admin.application_module module
  on module.application_id = app.application_id and module.module_code = 'ADMIN' and module.status = true
join admin.application_interface interface
  on interface.application_id = app.application_id
 and interface.module_id = module.module_id
 and interface.interface_code = expected.interface_code
join admin.role role
  on role.application_id = app.application_id and role.role_code = 'FINADMIN' and role.status = true
join admin.privilege privilege on privilege.privilege_code = 'FULL_ACCESS'
on conflict (role_id, interface_id, privilege_id)
do update set effect = 'ALLOW', status = true;

-- Copy the new interface assignments to every current FINADMIN user/organization pair.
insert into admin.user_role
  (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select distinct holder.user_id, role.role_id, holder.organization_id,
       app.application_id, module.module_id, interface.interface_id, true
from tmp_mfin_parties expected
join admin.application app on app.application_code = 'MFIN' and app.status = true
join admin.application_module module
  on module.application_id = app.application_id and module.module_code = 'ADMIN' and module.status = true
join admin.application_interface interface
  on interface.application_id = app.application_id
 and interface.module_id = module.module_id
 and interface.interface_code = expected.interface_code
join admin.role role
  on role.application_id = app.application_id and role.role_code = 'FINADMIN' and role.status = true
join admin.user_role holder on holder.role_id = role.role_id and holder.status = true
where not exists (
  select 1 from admin.user_role existing
  where existing.user_id = holder.user_id
    and existing.role_id = role.role_id
    and existing.organization_id = holder.organization_id
    and existing.interface_id = interface.interface_id
);

grant select, insert, update, delete on mfin.customer, mfin.vendor to authenticated;

alter table mfin.customer enable row level security;
drop policy if exists mfin_customer_select on mfin.customer;
create policy mfin_customer_select on mfin.customer for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['CUSTOMERS'], 'READ'));
drop policy if exists mfin_customer_insert on mfin.customer;
create policy mfin_customer_insert on mfin.customer for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['CUSTOMERS'], 'CREATE'));
drop policy if exists mfin_customer_update on mfin.customer;
create policy mfin_customer_update on mfin.customer for update to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['CUSTOMERS'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['CUSTOMERS'], 'UPDATE'));
drop policy if exists mfin_customer_delete on mfin.customer;
create policy mfin_customer_delete on mfin.customer for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['CUSTOMERS'], 'DELETE'));

alter table mfin.vendor enable row level security;
drop policy if exists mfin_vendor_select on mfin.vendor;
create policy mfin_vendor_select on mfin.vendor for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['VENDORS'], 'READ'));
drop policy if exists mfin_vendor_insert on mfin.vendor;
create policy mfin_vendor_insert on mfin.vendor for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['VENDORS'], 'CREATE'));
drop policy if exists mfin_vendor_update on mfin.vendor;
create policy mfin_vendor_update on mfin.vendor for update to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['VENDORS'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['VENDORS'], 'UPDATE'));
drop policy if exists mfin_vendor_delete on mfin.vendor;
create policy mfin_vendor_delete on mfin.vendor for delete to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['VENDORS'], 'DELETE'));

commit;
notify pgrst, 'reload schema';

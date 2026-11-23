begin;

update admin.application_interface
set parent_interface_id = null, display_order = 0
where interface_code in ('COUNTRIES', 'STATES', 'CITIES')
  and application_id = (select application_id from admin.application where application_code = 'ROOT');

delete from admin.user_role where interface_id in (
  select interface_id from admin.application_interface where interface_code in ('LOCATIONS', 'ORGANIZATION_APPLICATIONS')
);
delete from admin.role_interface_privilege where interface_id in (
  select interface_id from admin.application_interface where interface_code in ('LOCATIONS', 'ORGANIZATION_APPLICATIONS')
);
delete from admin.application_interface where interface_code in ('LOCATIONS', 'ORGANIZATION_APPLICATIONS')
  and application_id = (select application_id from admin.application where application_code = 'ROOT');

drop function if exists admin.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb);
drop index if exists admin.organization_application_organization_application_key;

commit;

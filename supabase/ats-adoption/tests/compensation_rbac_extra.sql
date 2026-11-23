-- LOCAL ONLY. Extra stand-ins so files 29 and 30 can run inside the RBAC chain (rbac_stubs, live auto-enablement migration, rbac_seed, then this, then files 24 and 26).
-- Models: module 11 = WFO People (the seed uses 11 for an MFIN module; moved here), the interface columns file 29 inserts, WFO_HR_EMPLOYEE = 70, WFO_HR_EMP_COMPENSATION = 133 (parent 70), and the roles HRADMIN / HRMANAGER.
alter table admin.application_interface add column if not exists parent_interface_id bigint, add column if not exists interface_name text, add column if not exists interface_description text,
  add column if not exists interface_type text, add column if not exists route text, add column if not exists component_key text, add column if not exists is_navigable boolean, add column if not exists display_order int;
update admin.application_interface set module_id = 12 where interface_code = 'MFIN_X';
update admin.application_module set application_id = 5 where module_id = 11;
insert into admin.application_interface (interface_id, application_id, module_id, interface_code, interface_name, interface_type, route, is_navigable, display_order) values
  (70, 5, 11, 'WFO_HR_EMPLOYEE', 'Employees', 'PAGE', '/wfo/people/employees', true, 10);
insert into admin.application_interface (interface_id, application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, is_navigable, display_order) values
  (133, 5, 11, 70, 'WFO_HR_EMP_COMPENSATION', 'Compensation', 'TAB', false, 40);
insert into admin.role (role_code, application_id, org_assignable) values ('HRADMIN', 5, false), ('HRMANAGER', 5, false);
insert into admin.role_application select role_id, 5 from admin.role where role_code in ('HRADMIN', 'HRMANAGER');
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id)
  select r.role_id, 133, p.privilege_id from admin.role r, admin.privilege p where r.role_code = 'HRADMIN' and p.privilege_code = 'FULL_ACCESS';

-- LOCAL ONLY. Extra stand-ins so file 34 can run inside the RBAC chain: module 26 (MFIN Payroll) holding MFIN_MONTHLY_PAYROLL, with the interface columns file 34 inserts.
alter table admin.application_interface add column if not exists parent_interface_id bigint, add column if not exists interface_name text, add column if not exists interface_description text,
  add column if not exists interface_type text, add column if not exists route text, add column if not exists component_key text, add column if not exists is_navigable boolean, add column if not exists display_order int;
insert into admin.application_module values (26, 4, 'MFIN_PAYROLL', true);
update admin.application_interface set module_id = 26, interface_name = 'Monthly Payroll', interface_type = 'PAGE', route = '/mfin/payroll/monthly', component_key = 'mfin.payroll.monthly', is_navigable = true, display_order = 10 where interface_code = 'MFIN_MONTHLY_PAYROLL';

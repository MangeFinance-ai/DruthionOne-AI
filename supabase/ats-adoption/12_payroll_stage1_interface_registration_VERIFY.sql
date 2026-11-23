-- Read-only. MFIN modules in menu order: Payroll (65) must sit between Documents (60) and Administration (70).
select module_id, module_code, display_order, status
from admin.application_module where application_id = 4 and status = true order by display_order, module_id;

select interface_id, interface_code, interface_name, route, component_key, module_id, is_navigable, status
from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL';

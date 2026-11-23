-- READ ONLY. Expected: WFO_MY_LEAVE order 40, WFO_MY_PAYSLIPS order 50.
select interface_id, interface_code, application_id, module_id, route, display_order, status
from admin.application_interface
where interface_code in ('WFO_MY_LEAVE', 'WFO_MY_PAYSLIPS')
order by display_order, interface_code;

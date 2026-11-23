-- Rollback for file 30: removes exactly the grant rows file 30 adds (and the materialized per-screen rows that came from them). WFO_HR_EMP_COMPENSATION (133) FULL_ACCESS for HRADMIN was never touched.
-- Run section A and/or B below as needed. Re-save HR Admin / HR Manager in the app afterwards if holders still show the screens.
begin;
-- A: HRADMIN
delete from admin.user_role ur using admin.role r, admin.application_interface ai
 where ur.role_id = r.role_id and r.role_code = 'HRADMIN' and ur.interface_id = ai.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX');
delete from admin.role_interface_privilege rip using admin.role r, admin.application_interface ai, admin.privilege p
 where rip.role_id = r.role_id and r.role_code = 'HRADMIN' and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id
   and ((ai.interface_code = 'WFO_HR_COMPENSATION' and p.privilege_code = 'READ') or (ai.interface_code in ('WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX') and p.privilege_code in ('READ', 'CREATE', 'UPDATE')));
-- B: HRMANAGER
delete from admin.user_role ur using admin.role r, admin.application_interface ai
 where ur.role_id = r.role_id and r.role_code = 'HRMANAGER' and ur.interface_id = ai.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX');
delete from admin.role_interface_privilege rip using admin.role r, admin.application_interface ai, admin.privilege p
 where rip.role_id = r.role_id and r.role_code = 'HRMANAGER' and rip.interface_id = ai.interface_id and rip.privilege_id = p.privilege_id and p.privilege_code = 'READ'
   and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX');
notify pgrst, 'reload schema';
commit;

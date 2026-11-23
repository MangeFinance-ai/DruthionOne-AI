-- ROLLBACK for file 73g (grants review, no ledger row). NOT APPLIED. Removes the report grants file 73g gave HRADMIN and HRMANAGER (READ and EXPORT on the seven WFO_RPT_* screens).
-- ORG_ADMIN and WFO_ADMIN keep their automatic access (files 24 and 26; the lock in 20261031110000 forbids reducing it). After it ran, save Role Permissions for HR Admin and HR Manager in the app so holders are synced.
begin;
delete from admin.role_interface_privilege x
using admin.role r, admin.application_interface ai, admin.privilege p
where x.role_id = r.role_id and r.role_code in ('HRADMIN', 'HRMANAGER') and x.interface_id = ai.interface_id
  and ai.interface_code in ('WFO_RPT_HEADCOUNT', 'WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE')
  and x.privilege_id = p.privilege_id and p.privilege_code in ('READ', 'EXPORT');
commit;

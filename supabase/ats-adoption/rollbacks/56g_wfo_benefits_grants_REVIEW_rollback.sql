-- ROLLBACK for 56g (the grants REVIEW file). NOT a migration. Removes every grant 56g added on the seven Employment & Benefits interfaces (the READ grants on WFO_HR_COMPENSATION are file 30's and are NOT removed), and re-activates the
-- non-READ privileges of HRADMIN on WFO_HR_EMP_COMPENSATION that Section C switched off (it cannot tell them from rows that were already inactive before 56g; check the list it prints). Then save the role grants in the app.
begin;
delete from admin.role_interface_privilege rip using admin.role r, admin.application_interface ai
 where rip.role_id = r.role_id and rip.interface_id = ai.interface_id
   and ai.interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS');
-- SECTION E of 56g (HRADMIN CREATE and UPDATE on WFO_CFG_LEAVE_TYPE, for "Add leave type"): remove it ONLY if HRADMIN did not hold these before 56g ran (the live record shows who held what; 56g's own output listed them).
delete from admin.role_interface_privilege rip using admin.role r, admin.application_interface ai, admin.privilege p
 where rip.role_id = r.role_id and r.role_code = 'HRADMIN' and rip.interface_id = ai.interface_id and ai.interface_code = 'WFO_CFG_LEAVE_TYPE' and rip.privilege_id = p.privilege_id and p.privilege_code in ('CREATE', 'UPDATE');
update admin.role_interface_privilege rip set status = true from admin.role r, admin.application_interface ai, admin.privilege p
 where rip.role_id = r.role_id and r.role_code = 'HRADMIN' and rip.interface_id = ai.interface_id and ai.interface_code = 'WFO_HR_EMP_COMPENSATION' and rip.privilege_id = p.privilege_id and p.privilege_code <> 'READ' and not rip.status;
select r.role_code, ai.interface_code, string_agg(p.privilege_code || case when rip.status then '' else ' (inactive)' end, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code in ('HRADMIN', 'HRMANAGER')
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION')
join admin.privilege p on p.privilege_id = rip.privilege_id group by 1, 2 order by 1, 2;
commit;

-- Read-only. Run after file 30 AND after the two role saves in the app. REPORTS who holds each Compensation row.
-- Expected: HRADMIN READ on the page, READ+CREATE+UPDATE on bank and tax, FULL_ACCESS on 133 (unchanged); HRMANAGER READ on all four; nobody else but the admin roles of file 29.
select ai.interface_code, r.role_code, string_agg(distinct p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status and rip.effect = 'ALLOW'
group by ai.interface_code, r.role_code order by 1, 2;

-- People who hold each row through a role (materialized per-screen rows), by role and organization. Zero for HRADMIN/HRMANAGER until the role saves in the app have run.
select ai.interface_code, r.role_code, ur.organization_id, count(distinct ur.auth_user_id) as people
from admin.user_role ur
join admin.role r on r.role_id = ur.role_id
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')
where ur.status group by 1, 2, 3 order by 1, 2, 3;

-- PAYROLL_ADMIN must hold none of them (expect 0).
select count(*) as payroll_admin_rows
from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code = 'PAYROLL_ADMIN'
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX') where rip.status;

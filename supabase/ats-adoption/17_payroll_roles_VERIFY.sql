-- Read-only. Expect ONE role (PAYROLL_ADMIN) with 8 rows: APPROVE, CREATE, DELETE, DOWNLOAD, EXPORT, PUBLISH, READ, UPDATE.
select r.role_code, count(*) as privilege_rows, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL'
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status = true group by r.role_code order by 1;

-- The role: application 4 (MFIN), active MFIN role_application; holders and enabled organizations are 0 until you do the steps in the file 17 header.
select r.role_code, r.application_id, ra.application_id as role_application_app, ra.status as ra_status,
       (select count(*) from admin.user_role ur where ur.role_id = r.role_id) as holder_rows,
       (select count(*) from admin.organization_role orr where orr.role_id = r.role_id and orr.status) as orgs_enabled
from admin.role r left join admin.role_application ra on ra.role_id = r.role_id where r.role_code = 'PAYROLL_ADMIN';

-- ORG_ADMIN must hold no payroll grant (expect 0).
select count(*) as org_admin_payroll_grants
from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code = 'ORG_ADMIN'
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL' where rip.status;

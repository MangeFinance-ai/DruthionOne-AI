-- READ-ONLY verification for file 56 (interfaces) and 56g (grants). Run after 56, and again after 56g and the in-app role save. It REPORTS and asserts nothing, except where a result says "must be 0".

-- 1. The seven new rows: all TAB, no route, active; the two HR tabs are children of WFO_HR_EMPLOYEE (43, 44); the five WFO_MY_ tabs are children of WFO_MY_PROFILE (60 to 100).
select c.interface_id, c.interface_code, c.interface_type, c.status, c.route, c.is_navigable, c.display_order, p.interface_code as parent
from admin.application_interface c left join admin.application_interface p on p.interface_id = c.parent_interface_id
where c.interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS', 'WFO_HR_COMPENSATION') order by c.display_order, c.interface_code;

-- 2. ORGANIZATION ADMINS AND WFO ADMINS: the file 24 and 26 triggers should have granted WFO_ADMIN every row automatically. If WFO_ADMIN is missing on any of the six, STOP and report. Do not grant by hand.
select ai.interface_code, r.role_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges_held
from admin.application_interface ai cross join (select role_id, role_code from admin.role where role_code in ('WFO_ADMIN', 'ORG_ADMIN')) r
left join admin.role_interface_privilege rip on rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.status and rip.effect = 'ALLOW'
left join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')
group by 1, 2 order by 1, 2;

-- 3. MUST BE 0 ROWS: any role holding more than READ on the five My Profile tabs (the My Profile page's UPDATE must not reach it). WFO_ADMIN is excluded: it holds FULL_ACCESS everywhere by design.
select r.role_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id join admin.privilege p on p.privilege_id = rip.privilege_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS')
where rip.status and rip.effect = 'ALLOW' and p.privilege_code <> 'READ' and r.role_code not in ('WFO_ADMIN', 'ORG_ADMIN') group by 1;

-- 4. After 56g: the HR roles on the compensation rows (expected: HRADMIN READ on 133 if Section C was kept; HRMANAGER READ only; neither can create or update bank or tax through the new section rows except HRADMIN).
select r.role_code, ai.interface_code, string_agg(p.privilege_code || case when rip.status then '' else ' (inactive)' end, ', ' order by p.privilege_code) as privileges
from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code in ('HRADMIN', 'HRMANAGER', 'EMPLOYEE')
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_EMP_LEAVE', 'WFO_HR_EMP_BENEFITS', 'WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS', 'WFO_HR_COMPENSATION', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX', 'WFO_CFG_LEAVE_TYPE')
join admin.privilege p on p.privilege_id = rip.privilege_id where rip.effect = 'ALLOW' group by 1, 2 order by 1, 2;

-- 5. Self-read policies and the relabel.
select policyname, tablename from pg_policies where schemaname = 'wfo' and policyname in ('wfo_employee_bank_account_select_own', 'wfo_employee_tax_profile_select_own', 'wfo_employee_compensation_select_own') order by 1;
select interface_code, interface_name from admin.application_interface where interface_code = 'WFO_HR_COMPENSATION';

-- 6. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112250000';

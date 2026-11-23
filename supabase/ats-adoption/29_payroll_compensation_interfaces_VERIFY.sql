-- Read-only. Run straight after file 29. It REPORTS; it asserts nothing. Read the second result set: WFO_ADMIN and ORG_ADMIN are expected to hold
-- FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT on each of the three rows (files 24 and 26, never before exercised by a real insert). If any is missing, STOP and report.
-- (MFIN_ADMIN and ORG_ADMIN belong to other applications (MFIN, ROOT), and a role may hold only screens of its OWN application (admin.fn_is_valid_role_interface), so both are expected to show NO privileges on these Workforce rows.
--  Organization admins reach the screens as holders of WFO_ADMIN: read the third result set, which counts the people holding each row through WFO_ADMIN, and compare it with the people who hold WFO_ADMIN today.)

select interface_id, interface_code, interface_name, interface_type, application_id, module_id, parent_interface_id, route, component_key, is_navigable, display_order, status
from admin.application_interface where interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX') order by display_order;

select ai.interface_code, r.role_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges_held, count(*) as privilege_rows
from admin.application_interface ai
cross join (select role_id, role_code from admin.role where role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'ORG_ADMIN')) r
left join admin.role_interface_privilege rip on rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.status and rip.effect = 'ALLOW'
left join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')
group by ai.interface_code, r.role_code order by ai.interface_code, r.role_code;

-- People holding each new row through WFO_ADMIN (materialized per-screen rows), by organization. Compare with the WFO_ADMIN holders you expect.
select ai.interface_code, ur.organization_id, count(distinct ur.auth_user_id) as people_via_wfo_admin
from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'WFO_ADMIN'
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')
where ur.status group by 1, 2 order by 1, 2;

-- Who else holds anything on them right now (expect none until file 30 is applied and holders are synced).
select ai.interface_code, r.role_code, string_agg(distinct p.privilege_code, ', ' order by p.privilege_code) as privileges_held
from admin.role_interface_privilege rip
join admin.role r on r.role_id = rip.role_id
join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')
join admin.privilege p on p.privilege_id = rip.privilege_id
where rip.status and r.role_code not in ('MFIN_ADMIN', 'WFO_ADMIN', 'ORG_ADMIN')
group by ai.interface_code, r.role_code order by 1, 2;

select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102120000' and name = 'payroll_compensation_interfaces') as present;

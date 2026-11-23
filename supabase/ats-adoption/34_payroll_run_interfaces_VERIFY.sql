-- Read-only. Run straight after file 34. It REPORTS; it asserts nothing. MFIN_ADMIN is expected to hold FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT on the new row (files 24 and 26).
-- WFO_ADMIN and ORG_ADMIN belong to other applications (WFO, ROOT) and a role may hold only screens of its OWN application (admin.fn_is_valid_role_interface), so both are expected to show NO privileges here.
-- Organization admins reach Payroll as MFIN_ADMIN holders: read the third result set. If MFIN_ADMIN is missing any of the five, STOP and report.
select interface_id, interface_code, interface_name, interface_type, application_id, module_id, parent_interface_id, route, component_key, is_navigable, display_order, status
from admin.application_interface where interface_code in ('MFIN_PAYROLL_RUN', 'MFIN_MONTHLY_PAYROLL') order by display_order;

select ai.interface_code, r.role_code, string_agg(p.privilege_code, ', ' order by p.privilege_code) as privileges_held, count(rip.privilege_id) as privilege_rows
from admin.application_interface ai
cross join (select role_id, role_code from admin.role where role_code in ('MFIN_ADMIN', 'WFO_ADMIN', 'ORG_ADMIN', 'PAYROLL_ADMIN')) r
left join admin.role_interface_privilege rip on rip.role_id = r.role_id and rip.interface_id = ai.interface_id and rip.status and rip.effect = 'ALLOW'
left join admin.privilege p on p.privilege_id = rip.privilege_id
where ai.interface_code in ('MFIN_PAYROLL_RUN', 'MFIN_MONTHLY_PAYROLL')
group by ai.interface_code, r.role_code order by ai.interface_code, r.role_code;

select ai.interface_code, ur.organization_id, count(distinct ur.auth_user_id) as people_via_mfin_admin
from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'MFIN_ADMIN'
join admin.application_interface ai on ai.interface_id = ur.interface_id and ai.interface_code in ('MFIN_PAYROLL_RUN', 'MFIN_MONTHLY_PAYROLL')
where ur.status group by 1, 2 order by 1, 2;

select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102160000' and name = 'payroll_run_interfaces') as present;

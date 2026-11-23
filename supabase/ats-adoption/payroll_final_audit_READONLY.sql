-- READ-ONLY payroll audit. Selects only. Paste into the Supabase SQL Editor; every row should say OK.
-- Check 11 is expected to FAIL until the owner runs file 22 (CREATE001, ROLL001, READ01) and decides about ADMIN (1 person, org 2).
with fns as (
  select p.oid, p.proname from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in (
    'fn_wfo_generate_payroll_run','fn_wfo_cancel_payroll_run','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail','fn_wfo_payslip_detail',
    'fn_wfo_set_payslip_line','fn_wfo_add_payslip_line','fn_wfo_remove_payslip_line','fn_wfo_approve_payslip','fn_wfo_publish_payslip',
    'fn_wfo_approve_payroll_run','fn_wfo_publish_payroll_run','fn_payslip_templates','fn_payslip_document','fn_payroll_register')
), mp as (
  select r.role_code, p.privilege_code, rip.status from admin.role_interface_privilege rip
  join admin.role r on r.role_id = rip.role_id join admin.privilege p on p.privilege_id = rip.privilege_id
  join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_MONTHLY_PAYROLL' where rip.status
), screens as (
  select r.role_code from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id
  join admin.application_interface ai on ai.interface_id = rip.interface_id
   and ai.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS')
  where rip.status and r.role_code not in ('DTS_CORE_ADMIN','ORG_ADMIN') group by 1
)
select '1 payroll functions exist, none executable by anon/PUBLIC' as check_name,
       case when (select count(*) from fns) = 15 and not exists (select 1 from fns where has_function_privilege('anon', oid, 'execute') or has_function_privilege('public', oid, 'execute')) then 'OK' else 'FAIL' end as result,
       (select count(*) from fns)::text || ' of 15 found' as detail
union all select '2 download log: RLS on, no table grant to authenticated',
       case when to_regclass('wfo.wfo_payroll_download_log') is not null and (select relrowsecurity from pg_class where oid = 'wfo.wfo_payroll_download_log'::regclass)
                 and not has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'select') then 'OK' else 'FAIL' end, ''
union all select '3 every published payslip has a version-1 snapshot',
       case when not exists (select 1 from wfo.wfo_payslip where status = 'published' and coalesce(snapshot_json->>'version', '') <> '1') then 'OK' else 'FAIL' end,
       (select count(*) from wfo.wfo_payslip where status = 'published' and coalesce(snapshot_json->>'version', '') <> '1')::text || ' bad'
union all select '4 net = gross - deductions on every payslip',
       case when not exists (select 1 from wfo.wfo_payslip where abs(coalesce(net_pay,0) - (coalesce(gross_pay,0) - coalesce(total_deductions,0))) > 0.005) then 'OK' else 'FAIL' end, ''
union all select '5 run totals equal the sums of their payslips',
       case when not exists (select 1 from wfo.wfo_payroll_run r where r.status <> 'cancelled' and exists (select 1 from wfo.wfo_payslip p where p.run_id = r.run_id) and (
              abs(coalesce(r.total_gross,0) - (select coalesce(sum(gross_pay),0) from wfo.wfo_payslip p where p.run_id = r.run_id)) > 0.005
           or abs(coalesce(r.total_net,0) - (select coalesce(sum(net_pay),0) from wfo.wfo_payslip p where p.run_id = r.run_id)) > 0.005
           or coalesce(r.employee_count,0) <> (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id))) then 'OK' else 'FAIL' end, ''
union all select '6 run status matches its payslips',
       case when not exists (select 1 from wfo.wfo_payroll_run r where (r.status = 'processed' and exists (select 1 from wfo.wfo_payslip p where p.run_id = r.run_id and p.status <> 'published'))
              or (r.status = 'processing' and exists (select 1 from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'draft'))) then 'OK' else 'FAIL' end, ''
union all select '7 nobody approved a payslip of a run they generated',
       case when not exists (select 1 from wfo.wfo_payslip p join wfo.wfo_payroll_run r on r.run_id = p.run_id where p.approved_by_auth_user_id is not null and p.approved_by_auth_user_id = r.run_by_auth_user_id) then 'OK' else 'FAIL' end, ''
union all select '8 MFIN_MONTHLY_PAYROLL: exactly PAYROLL_ADMIN, the eight privileges, nobody else, no FULL_ACCESS',
       case when (select count(distinct role_code) from mp) = 1 and (select count(*) from mp where role_code = 'PAYROLL_ADMIN') = 8
                 and not exists (select 1 from mp where privilege_code = 'FULL_ACCESS')
                 and not exists (select 1 from mp where role_code <> 'PAYROLL_ADMIN') then 'OK' else 'FAIL' end,
       (select coalesce(string_agg(distinct role_code, ', '), 'none') from mp)
union all select '9 org 181: 6 components, 7 compensation rows, one default active PAYROLL template',
       case when (select count(*) from wfo.wfo_payroll_component_config where organization_id = 181) = 6
                 and (select count(*) from wfo.wfo_employee_compensation where organization_id = 181) = 7
                 and (select count(*) from mfin.invoice_template where organization_id = 181 and template_type = 'PAYROLL' and is_default and status = 'ACTIVE') = 1 then 'OK' else 'FAIL' end, ''
union all select '10 templates: one active default per legal entity and type; layouts match the type',
       case when not exists (select 1 from mfin.invoice_template where is_default and status = 'ACTIVE' group by legal_entity_id, template_type having count(*) > 1)
                 and not exists (select 1 from mfin.invoice_template where (template_type = 'INVOICE' and layout_code <> 'CLASSIC') or (template_type = 'PAYROLL' and layout_code <> 'PAYSLIP')) then 'OK' else 'FAIL' end, ''
union all select '11 role screens held only by DTS_CORE_ADMIN and ORG_ADMIN',
       case when not exists (select 1 from screens) then 'OK' else 'FAIL' end,
       (select coalesce(string_agg(role_code, ', '), 'none extra') from screens)
union all select '12 HR roles hold nothing on payroll; EMPLOYEE keeps READ and DOWNLOAD on WFO_MY_PAYSLIPS',
       case when not exists (select 1 from mp where role_code in ('HRADMIN','HRMANAGER','EMPLOYEE'))
                 and (select count(distinct p.privilege_code) from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id and r.role_code = 'EMPLOYEE'
                      join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code = 'WFO_MY_PAYSLIPS'
                      join admin.privilege p on p.privilege_id = rip.privilege_id where rip.status and p.privilege_code in ('READ','DOWNLOAD')) = 2 then 'OK' else 'FAIL' end, ''
order by 1;

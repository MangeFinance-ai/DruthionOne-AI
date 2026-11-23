-- READ-ONLY SNAPSHOT for file 73. Run BEFORE applying. Every "must_be" column must read as stated; the rest is context.
-- 1. Nothing this file creates exists yet.
select to_regclass('wfo.wfo_report_export_log') as must_be_null_1, to_regclass('wfo.wfo_headcount_snapshot') as must_be_null_2,
       (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname like 'fn\_rpt\_%') as must_be_0_functions,
       (select count(*) from admin.application_interface where interface_code in ('WFO_RPT_ATTRITION', 'WFO_RPT_ATTENDANCE', 'WFO_RPT_COMPENSATION', 'WFO_RPT_RECRUITMENT', 'WFO_RPT_DIVERSITY', 'WFO_RPT_COMPLIANCE')) as must_be_0_interfaces;
-- 2. The Reports module as it stands (production, 12 Nov: module 22; WFO_RPT_HEADCOUNT 10, UTILIZATION 20, LEAVE 30, TIMESHEET 40, all component key wfo.coming-soon). The new rows take display_order 50 to 100 of the same module.
select interface_id, module_id, interface_code, interface_type, route, component_key, display_order, status from admin.application_interface where interface_code like 'WFO_RPT\_%' order by display_order;
-- 3. Context: the production data the reports will read (employees by status; hire / last working / department / location coverage).
select organization_id, count(*) as employees, count(hire_date) as with_hire_date, count(last_working_date) as with_last_working_date, count(department_id) as with_department, count(work_location_id) as with_location, count(legal_entity_uuid) as with_entity
  from wfo.wfo_employee group by 1 order by 2 desc;
-- 4. Postgres 15 or later is needed (UNIQUE NULLS NOT DISTINCT).
select current_setting('server_version_num')::integer >= 150000 as must_be_true_pg15;
-- 5. Indexes that already exist (the file does not duplicate the manager, leave request or leave ledger ones).
select indexname from pg_indexes where schemaname = 'wfo' and tablename in ('wfo_employee', 'wfo_leave_request', 'wfo_timesheet', 'wfo_timesheet_entry', 'wfo_ats_application') order by 1;

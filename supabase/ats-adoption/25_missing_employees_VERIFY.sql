-- READ-ONLY. Verify file 25. Nothing here writes.
select version, name from supabase_migrations.schema_migrations where version = '20261031120000';
-- the people this file created (employee_number came from the platform trigger)
select e.organization_id, e.employee_number, e.first_name, e.last_name, l.last_name_is_placeholder as surname_is_placeholder, e.employment_status, e.work_email, e.hire_date, e.auth_user_id
from app_audit.missing_employees_log l join wfo.wfo_employee e on e.employee_id = l.employee_id order by e.organization_id, e.employee_number;
-- must be empty: any of them with compensation, a payslip or a login
select l.employee_id from app_audit.missing_employees_log l
where exists (select 1 from wfo.wfo_employee_compensation c where c.employee_id = l.employee_id)
   or exists (select 1 from wfo.wfo_payslip p where p.employee_id = l.employee_id)
   or exists (select 1 from wfo.wfo_employee e where e.employee_id = l.employee_id and e.auth_user_id is not null);
-- org 181: active employees with no October 2026 compensation = what the Generate notice will report as skipped (expect 15 after this file with the two paid people unchanged)
select count(*) as skipped_if_generated_now
from wfo.wfo_employee e
where e.organization_id = 181 and e.employment_status = 'active'
  and not exists (select 1 from wfo.wfo_employee_compensation c where c.employee_id = e.employee_id and c.status and c.effective_from <= date '2026-10-31' and (c.effective_to is null or c.effective_to >= date '2026-10-01'));
-- duplicates by first name inside the organization (look at Udaya)
select organization_id, lower(first_name) as first_name, count(*) as how_many, string_agg(employee_number || ' ' || last_name, '; ' order by employee_number) as people
from wfo.wfo_employee where organization_id in (select distinct organization_id from app_audit.missing_employees_log) group by 1, 2 having count(*) > 1;

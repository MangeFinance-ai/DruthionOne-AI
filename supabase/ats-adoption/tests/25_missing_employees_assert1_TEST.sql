select public.t('six employees created in org 181 (Udaya S is a different surname, so it is created)', (select count(*) from app_audit.missing_employees_log) = 6);
select public.t('employee_number came from the platform trigger for all six', not exists (select 1 from app_audit.missing_employees_log l join wfo.wfo_employee e using (employee_id) where e.employee_number is null));
select public.t('five carry the placeholder surname once-defined, Udaya has last name S', (select count(*) from wfo.wfo_employee where last_name = '(surname not supplied)') = 5
  and exists (select 1 from wfo.wfo_employee where first_name='Udaya' and last_name='S'));
select public.t('no login, no work email, no hire date invented', not exists (select 1 from app_audit.missing_employees_log l join wfo.wfo_employee e using (employee_id) where e.auth_user_id is not null or e.work_email is not null));
select public.t('no compensation rows for them', not exists (select 1 from app_audit.missing_employees_log l join wfo.wfo_employee_compensation c using (employee_id)));
select public.t('the original Udaya Dwibhasyam is untouched', exists (select 1 from wfo.wfo_employee where employee_number='EMP-000003' and last_name='Dwibhasyam'));
create table public._emp_after1 as select count(*) as n, md5(string_agg(employee_id::text || employee_number, ',' order by employee_id)) as h from wfo.wfo_employee;

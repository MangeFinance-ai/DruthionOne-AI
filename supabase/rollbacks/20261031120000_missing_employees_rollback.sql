-- ROLLBACK of file 25. Deletes ONLY the employees file 25 created (the rows in app_audit.missing_employees_log, matched on employee_id AND creation_request_id).
-- Refuses if any of them has since gained compensation, a payslip, or a login; those need a person's decision, not a script
-- (see supabase/ats-adoption/manual-employee-cascade-delete.sql for a reviewed manual cascade).
begin;
do $pre$
declare v_n bigint;
begin
  if to_regclass('app_audit.missing_employees_log') is null then raise exception 'MISSING_EMPLOYEES_ROLLBACK: the log table is missing (file 25 not applied?). Nothing was changed.'; end if;
  select count(*) into v_n from app_audit.missing_employees_log l join wfo.wfo_employee_compensation c on c.employee_id = l.employee_id;
  if v_n > 0 then raise exception 'MISSING_EMPLOYEES_ROLLBACK: % compensation row(s) now exist for these employees. Nothing was changed.', v_n; end if;
  select count(*) into v_n from app_audit.missing_employees_log l join wfo.wfo_payslip p on p.employee_id = l.employee_id;
  if v_n > 0 then raise exception 'MISSING_EMPLOYEES_ROLLBACK: % payslip(s) now exist for these employees. Nothing was changed.', v_n; end if;
  select count(*) into v_n from app_audit.missing_employees_log l join wfo.wfo_employee e on e.employee_id = l.employee_id where e.auth_user_id is not null;
  if v_n > 0 then raise exception 'MISSING_EMPLOYEES_ROLLBACK: % of these employees now have a login. Nothing was changed.', v_n; end if;
end $pre$;
delete from wfo.wfo_employee e using app_audit.missing_employees_log l where e.employee_id = l.employee_id and e.creation_request_id = l.creation_request_id;
drop table app_audit.missing_employees_log;
delete from supabase_migrations.schema_migrations where version = '20261031120000';
notify pgrst, 'reload schema';
commit;

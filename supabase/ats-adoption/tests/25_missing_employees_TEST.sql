-- LOCAL ONLY. Setup + checks for file 25 on the payroll stand-in (run after local_stubs.sql + local_fixtures.sql, before 25). Adds what the stand-in lacks: the columns and the numbering trigger.
alter table wfo.wfo_employee add column if not exists employment_type text, add column if not exists creation_request_id uuid, add column if not exists work_email text, add column if not exists hire_date date;
create schema if not exists app_audit;
create function wfo.fn_wfo_employee_assign_number() returns trigger language plpgsql as $f$
begin if new.employee_number is null then new.employee_number := 'EMP-' || lpad((select count(*) + 1 from wfo.wfo_employee where organization_id = new.organization_id)::text, 6, '0'); end if; return new; end $f$;
alter table wfo.wfo_employee alter column employee_number drop not null;
create trigger trg_assign_number before insert on wfo.wfo_employee for each row execute function wfo.fn_wfo_employee_assign_number();
create or replace function public.t(p_name text, p_ok boolean) returns void language plpgsql as $f$
begin if p_ok then raise notice 'PASS %', p_name; else raise notice 'FAIL %', p_name; end if; end $f$;
create table public._emp_before as select count(*) as n, md5(string_agg(employee_id::text || employee_number, ',' order by employee_id)) as h from wfo.wfo_employee;

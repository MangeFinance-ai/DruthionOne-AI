-- Rollback for 20261006130000_wfo_update_employee.sql. Pure addition. The browser's direct UPDATE (RLS wfo_employee_update) still works without it.
begin;
drop function if exists wfo.fn_update_employee(uuid, jsonb);
commit;
notify pgrst, 'reload schema';

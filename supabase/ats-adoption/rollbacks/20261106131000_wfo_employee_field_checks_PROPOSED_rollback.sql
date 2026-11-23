-- Rollback of 20261106131000.
begin;
drop trigger if exists trg_wfo_employee_field_checks on wfo.wfo_employee;
drop trigger if exists trg_wfo_employee_personal_field_checks on wfo.wfo_employee_personal;
drop trigger if exists trg_wfo_employee_contact_field_checks on wfo.wfo_employee_contact;
drop trigger if exists trg_wfo_employee_address_field_checks on wfo.wfo_employee_address;
drop function if exists wfo.fn_wfo_employee_field_checks();
notify pgrst, 'reload schema';
commit;

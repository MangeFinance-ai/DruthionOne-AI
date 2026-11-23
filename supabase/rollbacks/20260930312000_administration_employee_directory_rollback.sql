begin;
drop function if exists admin.fn_administration_employee_directory();
commit;
notify pgrst, 'reload schema';

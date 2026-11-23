begin;
drop function if exists wfo.fn_employee_directory();
commit;
notify pgrst, 'reload schema';

-- Rollback for file 34: removes the MFIN_PAYROLL_RUN row AND every grant row that points at it (the automatic MFIN_ADMIN grants of files 24 and 26), because
-- role_interface_privilege and user_role reference admin.application_interface.
begin;
do $rb$
declare v_id bigint;
begin
  select interface_id into v_id from admin.application_interface where interface_code = 'MFIN_PAYROLL_RUN';
  if v_id is null then raise exception 'PAYROLL_RUN_IFACE_ROLLBACK: MFIN_PAYROLL_RUN does not exist.'; end if;
  delete from admin.user_role where interface_id = v_id;
  delete from admin.role_interface_privilege where interface_id = v_id;
  delete from admin.application_interface where interface_id = v_id;
end $rb$;
delete from supabase_migrations.schema_migrations where version = '20261102160000';
notify pgrst, 'reload schema';
commit;

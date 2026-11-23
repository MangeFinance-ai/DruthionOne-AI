-- Rollback for file 40: removes the four menu rows AND every grant row that points at them (the automatic MFIN_ADMIN grants of files 24 and 26), because
-- role_interface_privilege and user_role reference admin.application_interface.
begin;
do $rb$
declare v_ids bigint[];
begin
  select array_agg(interface_id) into v_ids from admin.application_interface where interface_code in ('MFIN_PAYROLL_HOME', 'MFIN_PAYROLL_STATUTORY', 'MFIN_PAYROLL_REPORTS', 'MFIN_PAYROLL_SETUP');
  if v_ids is null or cardinality(v_ids) <> 4 then raise exception 'PAYROLL_PAGES_IFACE_ROLLBACK: expected four rows, found %.', coalesce(cardinality(v_ids), 0); end if;
  delete from admin.user_role where interface_id = any (v_ids);
  delete from admin.role_interface_privilege where interface_id = any (v_ids);
  delete from admin.application_interface where interface_id = any (v_ids);
end $rb$;
delete from supabase_migrations.schema_migrations where version = '20261102220000';
notify pgrst, 'reload schema';
commit;

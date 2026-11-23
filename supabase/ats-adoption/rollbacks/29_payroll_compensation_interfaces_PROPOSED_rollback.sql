-- Rollback for file 29: removes the three interface rows AND every grant row that points at them (the automatic admin grants of files 24 and 26, and anything file 30 added),
-- because role_interface_privilege and user_role reference admin.application_interface. If file 26's lock refuses the removal of an administrator's grant, it names the rule;
-- in that case remove the rows through the lock's own documented route and run this again.
begin;
do $rb$
declare v_ids bigint[];
begin
  select array_agg(interface_id) into v_ids from admin.application_interface where interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX');
  if v_ids is null then raise exception 'COMPENSATION_IFACE_ROLLBACK: none of the three rows exists.'; end if;
  delete from admin.user_role where interface_id = any (v_ids);
  delete from admin.role_interface_privilege where interface_id = any (v_ids);
  delete from admin.application_interface where interface_id = any (v_ids);
  if exists (select 1 from admin.application_interface where interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX')) then
    raise exception 'COMPENSATION_IFACE_ROLLBACK: a row is still present.';
  end if;
end $rb$;
delete from supabase_migrations.schema_migrations where version = '20261102120000';
notify pgrst, 'reload schema';
commit;

-- Rollback for 16. Refuses if any grant still references EXPORT (roll back file 17 first).
begin;
do $g$
begin
  if exists (select 1 from admin.role_interface_privilege rip join admin.privilege p on p.privilege_id = rip.privilege_id where p.privilege_code = 'EXPORT') then
    raise exception 'EXPORT is still granted to a role; roll back file 17 first.';
  end if;
end $g$;
delete from admin.privilege where privilege_code = 'EXPORT';
delete from supabase_migrations.schema_migrations where version = '20261030160000';
notify pgrst, 'reload schema';
commit;

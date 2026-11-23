-- ROLLBACK for file 82a. Removes the MFIN_ADMIN grant rows and the MFIN_PAYROLL_POSTING interface row, then the ledger row.
-- Refuses while a user_role row references the interface (someone was individually granted it through the app after this
-- file ran -- that is a decision made later, not something this rollback should silently undo) or while any later file's
-- ledger row is applied (those files are written assuming this interface exists).
begin;
do $rb$
declare v_id bigint; v_users integer;
begin
  select interface_id into v_id from admin.application_interface where interface_code = 'MFIN_PAYROLL_POSTING';
  if v_id is null then
    raise exception 'PAY82A_ROLLBACK: MFIN_PAYROLL_POSTING does not exist. Nothing to roll back.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119076500') then
    raise exception 'PAY82A_ROLLBACK: a later file is applied; roll that back first. Nothing was changed.';
  end if;
  select count(*) into v_users from admin.user_role where interface_id = v_id;
  if v_users > 0 then
    raise exception 'PAY82A_ROLLBACK: % user_role row(s) reference this interface (someone was individually granted it). Remove those first if you really mean to roll back. Nothing was changed.', v_users;
  end if;
  delete from admin.role_interface_privilege where interface_id = v_id;
  delete from admin.application_interface where interface_id = v_id;
end $rb$;
delete from supabase_migrations.schema_migrations where version = '20261119076500';
notify pgrst, 'reload schema';
commit;

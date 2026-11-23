-- Rollback for file 28: removes the two delete lines and checks the result is the exact definition the file started from (md5 e6ff9fc3587842252331fb4eec5b0fb8).
-- If another cascade file was applied after 28, this check fails and nothing is changed: restore by hand from that file's own rollback chain.
begin;
do $restore$
declare
  v_def text := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_added text := E'  -- People pay data (20261102110000): bank accounts and tax profiles reference the employees deleted below.\n'
        || E'  delete from wfo.wfo_employee_bank_account     where organization_id = any(v_org_ids);\n'
        || E'  delete from wfo.wfo_employee_tax_profile      where organization_id = any(v_org_ids);\n';
begin
  if position(v_added in v_def) = 0 then
    raise exception 'PEOPLE_CASCADE_ROLLBACK: the added lines are not in the function (file 28 not applied, or the function changed since).';
  end if;
  execute replace(v_def, v_added, '');
  if md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) <> 'e6ff9fc3587842252331fb4eec5b0fb8' then
    raise exception 'PEOPLE_CASCADE_ROLLBACK: the restored function does not match the definition file 28 started from.';
  end if;
end $restore$;
delete from supabase_migrations.schema_migrations where version = '20261102110000';
notify pgrst, 'reload schema';
commit;

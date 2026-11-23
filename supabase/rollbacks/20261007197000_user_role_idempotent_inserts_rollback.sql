-- Rollback for 20261007197000_user_role_idempotent_inserts.sql: removes the appended ON CONFLICT clause again (exact text match).
begin;
do $unpatch$
declare v_sig text; v_old text; v_new text;
begin
  foreach v_sig in array array['admin.fn_assign_access(uuid[],bigint[],bigint)', 'admin.fn_sync_role_holders(bigint)', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)'] loop
    v_old := pg_get_functiondef(v_sig::regprocedure);
    v_new := replace(v_old, ' on conflict (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) where status do nothing;', ';');
    if v_new <> v_old then execute v_new; end if;
  end loop;
end $unpatch$;
commit;
notify pgrst, 'reload schema';

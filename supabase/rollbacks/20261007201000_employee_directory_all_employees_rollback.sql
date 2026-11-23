-- Rollback for 20261007201000_employee_directory_all_employees.sql: puts the administrator/login governance filter back (exact text), restoring the 20261007200000 behaviour.
begin;
do $unpatch$
declare
  v_old text; v_new text;
  v_anchor constant text := E'  where admin.fn_has_interface_privilege_in_org_or_ancestor(e.organization_id, array[''APP_USERS'']::text[], ''READ'')\n';
  v_filter constant text := E'    and e.auth_user_id is not null\n    and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id\n                where ur.auth_user_id = e.auth_user_id and ur.organization_id = e.organization_id and ur.status = true and r.status = true\n                  and r.organization_id is null and r.role_code in (''ADMIN'', ''ORG_ADMIN''))\n';
begin
  v_old := pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure);
  if v_old ~ 'ORG_ADMIN' then raise notice 'The filter is already present; nothing to do.'; return; end if;
  if position(v_anchor in v_old) = 0 then raise exception 'Anchor not found; nothing was changed.'; end if;
  v_new := replace(v_old, v_anchor, v_anchor || v_filter);
  execute v_new;
end $unpatch$;
commit;
notify pgrst, 'reload schema';

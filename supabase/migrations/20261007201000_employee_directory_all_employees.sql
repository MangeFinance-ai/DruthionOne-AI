-- Druthion One -- STAGE 5b of the admin.app_user decommissioning: Administration > Employees lists EVERY employee of the active organization. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- 20261007200000 kept a governance filter on the Administration directory (only employees holding the global ADMIN / ORG_ADMIN template, and only employees WITH a login). The requested behaviour
-- is the opposite: show the application-login state of ALL employees in the authorized active organization -- NO_LOGIN | LOGIN_DISABLED | PENDING_ACTIVATION | PASSWORD_CHANGE_REQUIRED | ACTIVE.
-- This forward migration removes exactly those two predicates from the live function body (an asserted text edit; nothing else changes). Unchanged and still enforced inside the function:
--   * the caller's ACTIVE organization is the scope (no subtree unless the explicit platform-wide mode, which only a global ADMIN in the provider organization may use);
--   * the APP_USERS READ permission boundary (own organization or an ancestor's grant) -- evaluated per row's organization;
--   * ROOT (Administration) must be effectively provisioned to the organization.
-- An employee without an Auth account is returned with auth_user_id NULL and account_state NO_LOGIN; the screen exposes Manage Access only for a linked row.
begin;

do $patch$
declare
  v_old text; v_new text;
  v_filter constant text := E'    and e.auth_user_id is not null\n    and exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id\n                where ur.auth_user_id = e.auth_user_id and ur.organization_id = e.organization_id and ur.status = true and r.status = true\n                  and r.organization_id is null and r.role_code in (''ADMIN'', ''ORG_ADMIN''))\n';
begin
  v_old := pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure);
  if position(v_filter in v_old) = 0 then
    raise exception 'The administrator/login filter was not found in admin.fn_administration_employee_directory(boolean) (already removed, or the body drifted). Nothing was changed.';
  end if;
  v_new := replace(v_old, v_filter, '');
  if v_new = v_old or v_new ~ 'ORG_ADMIN' then raise exception 'The directory edit did not apply cleanly. Nothing was changed.'; end if;
  execute v_new;
end $patch$;

do $post$ begin
  if pg_get_functiondef('admin.fn_administration_employee_directory(boolean)'::regprocedure) ~ 'app_user|ORG_ADMIN|active_application_id' then
    raise exception '20261007201000 post-condition failed.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_administration_employee_directory(boolean)', 'execute') or has_function_privilege('anon', 'admin.fn_administration_employee_directory(boolean)', 'execute') then
    raise exception '20261007201000 post-condition failed: unexpected ACL.';
  end if;
end $post$;

commit;
notify pgrst, 'reload schema';

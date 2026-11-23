-- Rollback for 20260910100000_organization_binding.sql
--
-- Restores the pre-migration state: policies without the organization predicate, no column
-- default, no composite FK, no fn_caller_organization_id.
--
-- ⚠️ Data note: rolling back removes the CONSTRAINT, not any data. Rows created while the
-- migration was live stay exactly as they are -- they were all valid under both models, since
-- the constraint only ever forbade rows. Nothing needs repairing.
--
-- ⚠️ Order note: 20260910110000 depends on fn_caller_organization_id (its
-- access_change_audit_select policy calls it). Roll that one back FIRST, or the drop below
-- fails on the dependency.

begin;

-- -- user_role policies, restored verbatim from 20260906150000_access_control_workspace.sql ---
drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE'));

drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE'));

drop policy if exists user_role_delete on admin.user_role;
create policy user_role_delete on admin.user_role for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'DELETE'));

-- -- app_user policies -------------------------------------------------------------------
drop policy if exists app_user_insert on admin.app_user;
create policy app_user_insert on admin.app_user for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE'));

drop policy if exists app_user_update on admin.app_user;
create policy app_user_update on admin.app_user for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'UPDATE'));

drop policy if exists app_user_delete on admin.app_user;
create policy app_user_delete on admin.app_user for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'DELETE'));

-- -- structure --------------------------------------------------------------------------
alter table admin.app_user alter column organization_id drop default;

alter table admin.user_role drop constraint if exists fk_user_role_user_org;
alter table admin.app_user drop constraint if exists uq_app_user_user_org;

comment on column admin.app_user.organization_id is null;

drop function if exists admin.fn_caller_organization_id();

commit;

notify pgrst, 'reload schema';

-- Rollback for 20260916130000_app_user_insert_admin_org_scope.sql
--
-- Restores app_user_insert to exactly the shape 20260910100000_organization_binding.sql left it
-- in: every caller, including a confirmed administrator, may only insert with their own
-- organization_id.
--
-- Data note: rolling back removes only the policy predicate. Any App User row a confirmed
-- administrator created in a different organization while this migration was live remains
-- exactly as it is -- it was a valid write under the policy that existed at the time, and this
-- rollback does not delete or move data.

begin;

drop policy if exists app_user_insert on admin.app_user;
create policy app_user_insert on admin.app_user for insert to authenticated
with check (
  admin.fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE')
  and organization_id is not distinct from admin.fn_caller_organization_id()
);

commit;

notify pgrst, 'reload schema';

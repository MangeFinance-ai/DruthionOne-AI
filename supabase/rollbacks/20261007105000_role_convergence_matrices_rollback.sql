-- Rollback for 20261007105000_role_convergence_matrices.sql.
-- Replays admin.role_convergence_log in reverse (INSERTED rows are deleted, DEACTIVATED rows reactivated, role_application rows removed) and puts ROOT's
-- default administrator role back to what the log recorded. Refuses if the log is absent (the migration never ran) -- it never guesses.
begin;
do $pre$ begin
  if to_regclass('admin.role_convergence_log') is null then raise exception 'role_convergence_log is missing: 20261007105000 did not run. Nothing was changed.'; end if;
end $pre$;

delete from admin.role_interface_privilege where role_interface_privilege_id::text in
  (select row_id from admin.role_convergence_log where migration = '20261007105000' and kind = 'role_interface_privilege' and action = 'INSERTED');
update admin.role_interface_privilege set status = true, updated_at = now() where role_interface_privilege_id::text in
  (select row_id from admin.role_convergence_log where migration = '20261007105000' and kind = 'role_interface_privilege' and action = 'DEACTIVATED');
delete from admin.role_application where role_application_id::text in
  (select row_id from admin.role_convergence_log where migration = '20261007105000' and kind = 'role_application' and action = 'INSERTED');
update admin.role_interface_privilege rip set status = coalesce((l.detail ->> 'previous_status')::boolean, rip.status),
       effect = coalesce(l.detail ->> 'previous_effect', rip.effect), updated_at = now()
from admin.role_convergence_log l
where l.migration = '20261007105000' and l.kind = 'role_interface_privilege' and l.action = 'REACTIVATED' and l.row_id = rip.role_interface_privilege_id::text;
update admin.role_application set status = false, updated_at = now() where role_application_id::text in
  (select row_id from admin.role_convergence_log where migration = '20261007105000' and kind = 'role_application' and action = 'REACTIVATED');
update admin.application a set default_admin_role_code = l.detail ->> 'previous'
from admin.role_convergence_log l
where l.migration = '20261007105000' and l.kind = 'application_default_admin' and l.row_id = a.application_id::text;

drop table admin.role_convergence_log;
commit;
notify pgrst, 'reload schema';

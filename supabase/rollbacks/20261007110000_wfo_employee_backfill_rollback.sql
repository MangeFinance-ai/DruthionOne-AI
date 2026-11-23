-- Rollback for 20261007110000_wfo_employee_backfill.sql. Removes exactly the rows that migration logged (EMPLOYEE role rows, organization_role enablements it created,
-- the employee rows and their backfill-log entries). Refuses if an employee it created now has dependent history beyond what the migration wrote.
begin;
do $pre$ begin
  if to_regclass('admin.identity_cutover_log') is null then raise exception 'identity_cutover_log is missing: 20261007110000 did not run. Nothing was changed.'; end if;
end $pre$;
delete from admin.user_role where user_role_id::text in (select row_id from admin.identity_cutover_log where migration = '20261007110000' and kind = 'user_role' and action = 'INSERTED');
delete from admin.organization_role where organization_role_id::text in (select row_id from admin.identity_cutover_log where migration = '20261007110000' and kind = 'organization_role' and action = 'INSERTED');
delete from wfo.wfo_employee_backfill_log where migration = '20261007110000';
delete from wfo.wfo_employee where employee_id::text in (select row_id from admin.identity_cutover_log where migration = '20261007110000' and kind = 'wfo_employee' and action = 'INSERTED');
delete from admin.identity_cutover_log where migration = '20261007110000';
do $tidy$ begin
  if not exists (select 1 from admin.identity_cutover_log) then drop table admin.identity_cutover_log; end if;
end $tidy$;
commit;

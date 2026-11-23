-- Rollback for 20261007104000_user_role_dedupe_and_uniqueness.sql: drops the unique index and re-inserts the archived surplus rows exactly as they were (same ids, same values).
begin;
drop index if exists admin.uq_user_role_active_assignment;
set local session_replication_role = replica;
insert into admin.user_role overriding system value
  select (jsonb_populate_record(null::admin.user_role, a.row_data)).*
  from app_audit.cutover_deleted_row_archive a
  where a.migration = '20261007104000' and a.table_name = 'admin.user_role'
    and not exists (select 1 from admin.user_role x where x.user_role_id = (a.row_data ->> 'user_role_id')::bigint);
delete from app_audit.cutover_deleted_row_archive where migration = '20261007104000';
do $tidy$ begin
  if not exists (select 1 from app_audit.cutover_deleted_row_archive) then drop table app_audit.cutover_deleted_row_archive; end if;
end $tidy$;
commit;
notify pgrst, 'reload schema';

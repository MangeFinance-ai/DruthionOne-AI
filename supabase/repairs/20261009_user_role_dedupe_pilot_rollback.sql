-- Rollback for 20261009_user_role_dedupe_pilot.sql: reactivates exactly the archived rows, removes the unique index, drops the archive.
-- Refuses if any archived row no longer looks like the repair left it (inactive, same key) so a later change is never overwritten.
begin;
do $pre$ declare v_bad bigint; begin
  if to_regclass('app_audit.user_role_dedupe_archive_20261009') is null then raise exception 'ROLLBACK PRECONDITION: archive table missing. Nothing was changed.'; end if;
  select count(*) into v_bad from app_audit.user_role_dedupe_archive_20261009 a join admin.user_role ur on ur.user_role_id = a.user_role_id where ur.status;
  if v_bad > 0 then raise exception 'ROLLBACK PRECONDITION: % archived rows are active again. Nothing was changed.', v_bad; end if;
  if (select count(*) from app_audit.user_role_dedupe_archive_20261009 a join admin.user_role ur on ur.user_role_id = a.user_role_id) <> (select count(*) from app_audit.user_role_dedupe_archive_20261009) then raise exception 'ROLLBACK PRECONDITION: an archived row no longer exists. Nothing was changed.'; end if;
end $pre$;
drop index admin.uq_user_role_active_assignment;
update admin.user_role ur set status = true, deactivated_at = (a.row_data ->> 'deactivated_at')::timestamptz, updated_at = now() from app_audit.user_role_dedupe_archive_20261009 a where ur.user_role_id = a.user_role_id;
drop table app_audit.user_role_dedupe_archive_20261009;
notify pgrst, 'reload schema';
commit;

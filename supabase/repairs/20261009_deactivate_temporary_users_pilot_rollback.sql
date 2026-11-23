-- Rollback: reactivates exactly the memberships and role rows recorded by the repair, then drops its archive.
begin;
do $pre$ begin if to_regclass('app_audit.temp_user_deactivation_archive_20261009') is null then raise exception 'ROLLBACK PRECONDITION: archive missing. Nothing was changed.'; end if; end $pre$;
update admin.user_organization uo set status = true, updated_at = now() from app_audit.temp_user_deactivation_archive_20261009 a where a.kind = 'user_organization' and uo.user_organization_id::text = a.row_id;
update admin.user_role ur set status = true, deactivated_at = null, updated_at = now() from app_audit.temp_user_deactivation_archive_20261009 a where a.kind = 'user_role' and ur.user_role_id::text = a.row_id;
drop table app_audit.temp_user_deactivation_archive_20261009;
notify pgrst, 'reload schema';
commit;

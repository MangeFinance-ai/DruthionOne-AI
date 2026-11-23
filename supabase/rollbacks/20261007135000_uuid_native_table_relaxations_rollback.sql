-- Rollback for 20261007135000_uuid_native_table_relaxations.sql. Refuses if any relaxed numeric column now holds NULL (rows written after the cutover).
begin;
do $r$ begin
  if exists (select 1 from admin.organization_owner_designation where user_id is null or designated_by_user_id is null)
     or exists (select 1 from admin.user_activation_event where app_user_id is null) or exists (select 1 from admin.user_invitation where app_user_id is null)
     or exists (select 1 from admin.user_creation_request where requested_by_user_id is null) or exists (select 1 from app_audit.event where actor_user_id is null)
     or exists (select 1 from app_audit.user_login_session where app_user_id is null) then
    raise exception 'Rollback refused: rows with a NULL legacy user id exist (written after the cutover). Backfill them from admin.app_user by auth_user_id first.';
  end if;
end $r$;
drop index if exists admin.idx_user_invitation_active_auth;
drop index if exists app_audit.idx_user_login_session_auth_user;
alter table app_audit.user_login_session alter column app_user_id set not null;
alter table app_audit.event alter column actor_user_id set not null;
alter table admin.user_creation_request alter column requested_by_user_id set not null;
alter table admin.user_invitation alter column app_user_id set not null;
alter table admin.user_activation_event alter column app_user_id set not null;
alter table admin.organization_owner_designation drop constraint uq_organization_owner_designation;
alter table admin.organization_owner_designation add constraint uq_organization_owner_designation unique (organization_id, user_id);
alter table admin.organization_owner_designation drop constraint chk_organization_owner_designation_removal;
alter table admin.organization_owner_designation add constraint chk_organization_owner_designation_removal
  check ((status and removed_at is null and removed_by_user_id is null) or ((not status) and removed_at is not null));
alter table admin.organization_owner_designation alter column auth_user_id drop not null;
alter table admin.organization_owner_designation alter column user_id set not null, alter column designated_by_user_id set not null;
commit;

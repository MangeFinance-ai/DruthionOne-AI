-- Rollback for 20260926100000_secure_user_activation.sql. Invitation/audit rows are evidence;
-- refuse to discard them rather than silently erase activation history.
begin;
do $$ begin
  if exists (select 1 from admin.user_invitation) or exists (select 1 from admin.user_activation_event) then
    raise exception 'Activation history exists; refusing destructive rollback.';
  end if;
end $$;
drop trigger if exists trg_cancel_invitations_for_inactive_user on admin.app_user;
drop function if exists admin.fn_cancel_invitations_for_inactive_user();
drop table if exists admin.user_activation_event;
drop table if exists admin.user_invitation;
alter table admin.app_user drop constraint if exists chk_app_user_account_state;
alter table admin.app_user drop column if exists invitation_expires_at, drop column if exists invitation_sent_at,
  drop column if exists account_state, drop column if exists invitation_email;
alter table admin.user_creation_request drop constraint if exists chk_user_creation_request_status;
alter table admin.user_creation_request add constraint chk_user_creation_request_status check
  (status in ('Draft', 'Submitted', 'Approved', 'Rejected', 'Provisioned', 'Invitation Sent', 'Activated', 'Retired'));
alter table admin.user_creation_request drop column if exists invitation_cancelled_at,
  drop column if exists invitation_expires_at, drop column if exists invitation_sent_at;
-- The prior fn_provision_app_user_from_request is intentionally not reconstructed here: it is
-- applied history. Restoring that insecure personal-email fallback needs an explicit reviewed migration.
commit;
notify pgrst, 'reload schema';

-- Rollback for 20260930150000_admin_set_password.sql
begin;

alter table admin.user_activation_event drop constraint if exists user_activation_event_event_type_check;
alter table admin.user_activation_event add constraint user_activation_event_event_type_check
  check (event_type = any (array['INVITATION_CREATED','INVITATION_RESENT','INVITATION_CANCELLED','INVITATION_OPENED','ACTIVATED','ACCOUNT_DISABLED']));

alter table admin.app_user drop column if exists must_change_password;

commit;

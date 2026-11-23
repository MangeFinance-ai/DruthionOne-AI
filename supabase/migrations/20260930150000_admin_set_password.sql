-- Druthion One -- adds the storage this pass needs for an admin-initiated password set,
-- ALONGSIDE the existing invitation-link flow (not replacing it -- confirmed with the user).
-- admin.app_user.auth_user_id already exists; no migration needed for that column.
--
-- Schema: admin. Reversible: supabase/rollbacks/20260930150000_admin_set_password_rollback.sql

begin;

alter table admin.app_user
  add column if not exists must_change_password boolean not null default false;

alter table admin.user_activation_event drop constraint if exists user_activation_event_event_type_check;
alter table admin.user_activation_event add constraint user_activation_event_event_type_check
  check (event_type = any (array['INVITATION_CREATED','INVITATION_RESENT','INVITATION_CANCELLED','INVITATION_OPENED','ACTIVATED','ACCOUNT_DISABLED','PASSWORD_SET_BY_ADMIN']));

commit;

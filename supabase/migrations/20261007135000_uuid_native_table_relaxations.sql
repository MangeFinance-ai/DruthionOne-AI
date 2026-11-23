-- Druthion One -- STAGE 4a-2 of the admin.app_user decommissioning: let UUID-only writers insert into the tables that still REQUIRED a legacy numeric user id.
-- (docs/APP-USER-DECOMMISSION-PLAN.md) Production NOT NULL numeric user columns found 2026-10-06: organization_owner_designation.user_id / designated_by_user_id,
-- user_activation_event.app_user_id, user_invitation.app_user_id, user_creation_request.requested_by_user_id, app_audit.event.actor_user_id, app_audit.user_login_session.app_user_id.
-- Each already has a backfilled UUID twin (migration 20261007100000). Additive/relaxing only; nothing is dropped.
begin;
do $pre$ begin
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization_owner_designation' and column_name = 'auth_user_id') then
    raise exception '20261007135000 requires migration 20261007100000. Nothing was changed.';
  end if;
  if exists (select 1 from admin.organization_owner_designation where auth_user_id is null) then
    raise exception '20261007135000: owner-designation rows without a UUID twin exist. Nothing was changed.';
  end if;
end $pre$;

alter table admin.organization_owner_designation alter column user_id drop not null, alter column designated_by_user_id drop not null;
alter table admin.organization_owner_designation alter column auth_user_id set not null;
alter table admin.organization_owner_designation drop constraint if exists chk_organization_owner_designation_removal;
alter table admin.organization_owner_designation add constraint chk_organization_owner_designation_removal
  check ((status and removed_at is null and removed_by_auth_user_id is null) or ((not status) and removed_at is not null));
alter table admin.organization_owner_designation drop constraint if exists uq_organization_owner_designation;
alter table admin.organization_owner_designation add constraint uq_organization_owner_designation unique (organization_id, auth_user_id);

alter table admin.user_activation_event alter column app_user_id drop not null;
alter table admin.user_invitation alter column app_user_id drop not null;
alter table admin.user_creation_request alter column requested_by_user_id drop not null;
alter table app_audit.event alter column actor_user_id drop not null;
alter table app_audit.user_login_session alter column app_user_id drop not null;

create index if not exists idx_user_invitation_active_auth on admin.user_invitation (auth_user_id) where used_at is null and cancelled_at is null and superseded_at is null;
create index if not exists idx_user_login_session_auth_user on app_audit.user_login_session (auth_user_id);
commit;

-- Rollback for 20260927201600_d1_identity_request_integrity.sql.
-- Apply only when no request assignment/history data needs to be retained. It intentionally
-- refuses to silently discard normalized D1 workflow history.

begin;

do $preflight$
begin
  if to_regclass('admin.user_creation_request_assignment') is not null
     and exists (select 1 from admin.user_creation_request_assignment) then
    raise exception 'Refusing rollback: admin.user_creation_request_assignment contains data. Preserve it or use a corrective forward migration.';
  end if;
  if to_regclass('admin.user_creation_request_status_history') is not null
     and exists (select 1 from admin.user_creation_request_status_history) then
    raise exception 'Refusing rollback: admin.user_creation_request_status_history contains data. Preserve it or use a corrective forward migration.';
  end if;
  if to_regclass('admin.user_invitation') is not null
     and exists (select 1 from admin.user_invitation) then
    raise exception 'Refusing rollback: admin.user_invitation contains data. Sent invitations cannot be safely retracted.';
  end if;
  if to_regclass('admin.organization_owner_designation') is not null
     and exists (select 1 from admin.organization_owner_designation) then
    raise exception 'Refusing rollback: organization owner designations contain history.';
  end if;
end
$preflight$;

drop trigger if exists trg_user_creation_request_record_status_history on admin.user_creation_request;
drop function if exists admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb);
drop function if exists admin.fn_user_creation_request_record_status_history();
drop table if exists admin.user_creation_request_status_history;
drop table if exists admin.user_creation_request_assignment;
drop table if exists admin.user_activation_event;
drop table if exists admin.user_invitation;
drop function if exists admin.fn_root_organization_owner_contacts();
drop function if exists admin.fn_set_organization_owner_designation(bigint,bigint,boolean);
drop function if exists admin.fn_set_user_role_assignment_status(bigint,bigint,bigint,boolean);
drop function if exists admin.fn_set_user_organization_membership_status(bigint,bigint,boolean);
drop table if exists admin.organization_owner_designation;
alter table admin.user_creation_request drop constraint if exists chk_user_creation_request_status;
alter table admin.user_creation_request add constraint chk_user_creation_request_status check (
  status in ('Submitted', 'Approved', 'Rejected', 'Provisioned', 'Retired')
);
alter table admin.app_user drop constraint if exists chk_app_user_account_state;
alter table admin.app_user drop column if exists activated_at, drop column if exists invitation_expires_at, drop column if exists invitation_sent_at, drop column if exists account_state, drop column if exists invitation_email;
alter table admin.user_creation_request drop column if exists invitation_cancelled_at, drop column if exists invitation_expires_at, drop column if exists invitation_sent_at;
drop index if exists admin.uq_app_user_auth_user_id_not_null;

notify pgrst, 'reload schema';
commit;

-- Administrator-managed activation.  This deliberately replaces the earlier
-- "invite the personal address and let Auth choose an identity" behaviour.
-- The live platform schema is admin; app_audit is not yet deployed as
-- a schema here, so the append-only activation audit tables live beside the
-- existing user_login_session/password_admin_audit tables until that migration.
begin;

do $$ begin
  if to_regclass('admin.app_user') is null
     or to_regclass('admin.user_creation_request') is null then
    raise exception 'app_user and user_creation_request are required.';
  end if;
end $$;

alter table admin.app_user
  add column if not exists invitation_email text,
  add column if not exists account_state text not null default 'ACTIVE',
  add column if not exists invitation_sent_at timestamptz,
  add column if not exists invitation_expires_at timestamptz;

alter table admin.user_creation_request
  add column if not exists invitation_sent_at timestamptz,
  add column if not exists invitation_expires_at timestamptz,
  add column if not exists invitation_cancelled_at timestamptz;
alter table admin.user_creation_request drop constraint if exists chk_user_creation_request_status;
alter table admin.user_creation_request add constraint chk_user_creation_request_status check
  (status in ('Draft', 'Submitted', 'Approved', 'Rejected', 'Provisioned', 'Invitation Sent', 'Invitation Cancelled', 'Activated', 'Retired'));

alter table admin.app_user drop constraint if exists chk_app_user_account_state;
alter table admin.app_user add constraint chk_app_user_account_state check
  (account_state in ('PENDING_LOGIN_IDENTITY', 'PENDING_ACTIVATION', 'ACTIVE_PENDING_ACCESS', 'ACTIVE', 'INACTIVE'));
comment on column admin.app_user.email is
  'Permanent login_email. It is never inferred from invitation_email.';
comment on column admin.app_user.invitation_email is
  'Delivery-only address for an activation link; never an authentication identity.';

create table if not exists admin.user_invitation (
  user_invitation_id bigint generated always as identity primary key,
  app_user_id bigint not null references admin.app_user(user_id) on delete restrict,
  token_hash text not null unique,
  created_by_user_id bigint references admin.app_user(user_id),
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  opened_at timestamptz,
  used_at timestamptz,
  cancelled_at timestamptz,
  superseded_at timestamptz,
  constraint chk_user_invitation_expiry check (expires_at > created_at)
);
create index if not exists idx_user_invitation_active on admin.user_invitation(app_user_id)
  where used_at is null and cancelled_at is null and superseded_at is null;
alter table admin.user_invitation enable row level security;
revoke all on admin.user_invitation from anon, authenticated;

create table if not exists admin.user_activation_event (
  user_activation_event_id bigint generated always as identity primary key,
  app_user_id bigint not null references admin.app_user(user_id),
  event_type text not null check (event_type in ('INVITATION_CREATED','INVITATION_RESENT','INVITATION_CANCELLED','INVITATION_OPENED','ACTIVATED','ACCOUNT_DISABLED')),
  occurred_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb
);
alter table admin.user_activation_event enable row level security;
revoke all on admin.user_activation_event from anon, authenticated;

-- Retirement/disablement must invalidate a personal-email link even if it remains in an inbox.
create or replace function admin.fn_cancel_invitations_for_inactive_user()
returns trigger language plpgsql security definer set search_path = admin, pg_temp as \$\$
begin
  if old.status and not new.status then
    update admin.user_invitation set cancelled_at = now()
    where app_user_id = new.user_id and used_at is null and cancelled_at is null and superseded_at is null;
    insert into admin.user_activation_event(app_user_id, event_type) values (new.user_id, 'ACCOUNT_DISABLED');
  end if;
  return new;
end \$\$;
drop trigger if exists trg_cancel_invitations_for_inactive_user on admin.app_user;
create trigger trg_cancel_invitations_for_inactive_user after update of status on admin.app_user
  for each row execute function admin.fn_cancel_invitations_for_inactive_user();

-- Override only the provisioning step. A missing corporate login identity is
-- a valid pending state, never a reason to turn a personal mailbox into login.
create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
returns jsonb language plpgsql security definer set search_path = admin, pg_temp as $$
declare
  v_caller bigint; v_request admin.user_creation_request; v_user_id bigint;
  v_sequence text; v_login_email text;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller := admin.fn_caller_user_id();
  select * into v_request from admin.user_creation_request where user_creation_request_id=p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_request.status <> 'Approved' then raise exception 'Only an Approved request can be provisioned (this one is %).', v_request.status; end if;
  v_login_email := nullif(lower(btrim(coalesce(v_request.work_email, ''))), '');
  if v_login_email is not null and exists (select 1 from admin.app_user where lower(email)=v_login_email) then
    raise exception 'An app user with this corporate login email already exists.';
  end if;
  -- app_user.email predates separate login_email. The placeholder cannot authenticate because
  -- no Auth identity is created until work_email is supplied; it is never the personal address.
  if v_login_email is null then v_login_email := 'pending-' || v_request.user_creation_request_id || '@invalid.druthion'; end if;
  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id'); v_user_id := nextval(v_sequence);
  insert into admin.app_user (user_id, organization_id, email, invitation_email, display_name, first_name, last_name, status, account_state, user_code)
  overriding system value values
    (v_user_id, v_request.requested_organization_id, v_login_email, lower(btrim(v_request.personal_email)), v_request.display_name, v_request.first_name, v_request.last_name, true,
     case when nullif(btrim(coalesce(v_request.work_email,'')), '') is null then 'PENDING_LOGIN_IDENTITY' else 'PENDING_ACTIVATION' end,
     'DT' || lpad(v_user_id::text, greatest(5, length(v_user_id::text)), '0'));
  -- A requested default role is recorded as pending, not made effective. Its existing grants
  -- therefore cannot surface in navigation until the authorized approval path activates it.
  if v_request.requested_role_id is not null and not exists (
    select 1 from admin.user_role where user_id=v_user_id and organization_id=v_request.requested_organization_id and role_id=v_request.requested_role_id
  ) then
    insert into admin.user_role(user_id, organization_id, role_id, status, assigned_by, assigned_at)
    values (v_user_id, v_request.requested_organization_id, v_request.requested_role_id, false, v_caller, now());
  end if;
  update admin.user_creation_request set status='Provisioned', provisioned_by_user_id=v_caller, provisioned_at=now(), created_app_user_id=v_user_id where user_creation_request_id=p_request_id;
  return jsonb_build_object('app_user_id',v_user_id,'login_email',case when v_request.work_email is null or btrim(v_request.work_email)='' then null else v_login_email end,'account_state',case when v_request.work_email is null or btrim(v_request.work_email)='' then 'PENDING_LOGIN_IDENTITY' else 'PENDING_ACTIVATION' end);
end $$;
revoke all on function admin.fn_provision_app_user_from_request(bigint) from public;
grant execute on function admin.fn_provision_app_user_from_request(bigint) to authenticated;

commit;
notify pgrst, 'reload schema';

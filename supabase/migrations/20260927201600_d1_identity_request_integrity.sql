-- Druthion One — D1 identity/request integrity foundation.
--
-- D1 owns app_user, user_creation_request and their dependent workflow records. This migration
-- deliberately does NOT mutate organization, organization_application, role, privilege, or
-- hierarchy logic. It consumes those objects only through foreign keys so subsequent D1
-- provisioning functions can validate exact organization/application/role pairs against the D2
-- foundation instead of treating independent arrays as a cross product.
--
-- Reversible: supabase/rollbacks/20260927201600_d1_identity_request_integrity_rollback.sql

begin;
set local lock_timeout = '5s';
set local statement_timeout = '30s';

-- ── Preflight: refuse an ambiguous or incomplete catalog before any write. ────────────────
do $preflight$
declare
  v_duplicates bigint;
begin
  if to_regclass('admin.app_user') is null
     or to_regclass('admin.user_creation_request') is null
     or to_regclass('admin.organization') is null
     or to_regclass('admin.application') is null
     or to_regclass('admin.role') is null
     or to_regclass('admin.user_organization') is null
     or to_regclass('admin.user_role') is null then
    raise exception 'D1 identity/request integrity requires the admin identity and D2 catalog tables. Nothing was changed.';
  end if;

  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null
     or to_regprocedure('admin.fn_is_valid_user_role_assignment(bigint,bigint,bigint,bigint,bigint,bigint)') is null
     or to_regprocedure('admin.fn_can_manage_user_organization(bigint,text)') is null
     or to_regprocedure('admin.fn_caller_user_id()') is null
     or to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'Required D2 entitlement/role validators are absent. Nothing was changed.';
  end if;

  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'app_user' and column_name = 'auth_user_id'
  ) then
    raise exception 'admin.app_user.auth_user_id is required. Nothing was changed.';
  end if;

  select count(*) into v_duplicates
  from (
    select auth_user_id
    from admin.app_user
    where auth_user_id is not null
    group by auth_user_id
    having count(*) > 1
  ) duplicate_auth_links;
  if v_duplicates <> 0 then
    raise exception 'Refusing to add the unique Auth linkage: % duplicate non-null auth_user_id value(s) exist. Repair them explicitly first.', v_duplicates;
  end if;
end
$preflight$;

-- One completed platform identity can link to exactly one Auth identity. NULL remains valid for
-- prepared/invited records; a partial unique index is intentional, not a missing NOT NULL.
create unique index if not exists uq_app_user_auth_user_id_not_null
  on admin.app_user (auth_user_id)
  where auth_user_id is not null;

-- Invitation state is D1-owned and stores only a hash of the activation secret. Auth remains
-- the password authority; no password/token is ever written to app_user.
alter table admin.app_user
  add column if not exists invitation_email text,
  add column if not exists account_state text not null default 'ACTIVE',
  add column if not exists invitation_sent_at timestamptz,
  add column if not exists invitation_expires_at timestamptz,
  add column if not exists activated_at timestamptz;

alter table admin.app_user drop constraint if exists chk_app_user_account_state;
alter table admin.app_user add constraint chk_app_user_account_state check (
  account_state in ('PENDING_LOGIN_IDENTITY', 'PENDING_ACTIVATION', 'ACTIVE_PENDING_ACCESS', 'ACTIVE', 'INACTIVE')
);

alter table admin.user_creation_request
  add column if not exists invitation_sent_at timestamptz,
  add column if not exists invitation_expires_at timestamptz,
  add column if not exists invitation_cancelled_at timestamptz;

alter table admin.user_creation_request drop constraint if exists chk_user_creation_request_status;
alter table admin.user_creation_request add constraint chk_user_creation_request_status check (
  status in ('Draft', 'Submitted', 'Approved', 'Rejected', 'Provisioned', 'Invitation Sent', 'Invitation Cancelled', 'Activated', 'Retired')
);

create table if not exists admin.user_invitation (
  user_invitation_id bigint generated always as identity primary key,
  app_user_id bigint not null references admin.app_user(user_id) on delete restrict,
  token_hash text not null unique,
  created_by_user_id bigint references admin.app_user(user_id) on delete restrict,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  opened_at timestamptz,
  used_at timestamptz,
  cancelled_at timestamptz,
  superseded_at timestamptz,
  constraint chk_user_invitation_expiry check (expires_at > created_at)
);
create index if not exists idx_user_invitation_active
  on admin.user_invitation(app_user_id)
  where used_at is null and cancelled_at is null and superseded_at is null;

create table if not exists admin.user_activation_event (
  user_activation_event_id bigint generated always as identity primary key,
  app_user_id bigint not null references admin.app_user(user_id) on delete restrict,
  event_type text not null check (event_type in ('INVITATION_CREATED','INVITATION_RESENT','INVITATION_CANCELLED','INVITATION_OPENED','ACTIVATED','ACCOUNT_DISABLED')),
  occurred_at timestamptz not null default now(),
  metadata jsonb not null default '{}'::jsonb
);

alter table admin.user_invitation enable row level security;
alter table admin.user_activation_event enable row level security;
revoke all on admin.user_invitation, admin.user_activation_event from anon, authenticated;

-- Explicit designation is intentionally separate from role names. A root-facing contact list
-- must never expose every person holding a role whose display label happens to contain "admin".
create table if not exists admin.organization_owner_designation (
  organization_owner_designation_id bigint generated always as identity primary key,
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  user_id bigint not null references admin.app_user(user_id) on delete restrict,
  status boolean not null default true,
  designated_by_user_id bigint not null references admin.app_user(user_id) on delete restrict,
  designated_at timestamptz not null default now(),
  removed_by_user_id bigint references admin.app_user(user_id) on delete restrict,
  removed_at timestamptz,
  updated_at timestamptz not null default now(),
  constraint uq_organization_owner_designation unique (organization_id, user_id),
  constraint chk_organization_owner_designation_removal check (
    (status and removed_at is null and removed_by_user_id is null)
    or (not status and removed_at is not null)
  )
);

comment on table admin.organization_owner_designation is
  'Explicit D1-owned designation of a customer organization administrative contact. This is not inferred from a role name and is the sole source for Root-facing customer owner contact projections.';

alter table admin.organization_owner_designation enable row level security;
revoke all on admin.organization_owner_designation from anon, authenticated;

create or replace function admin.fn_set_organization_owner_designation(
  p_organization_id bigint,
  p_user_id bigint,
  p_status boolean
)
returns admin.organization_owner_designation
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
declare
  v_caller bigint;
  v_result admin.organization_owner_designation;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller := admin.fn_caller_user_id();
  if v_caller is null then raise exception 'No active app user found for the caller.'; end if;
  if p_organization_id is null or p_user_id is null then raise exception 'Organization and user are required.'; end if;
  if not (
    admin.fn_is_confirmed_administrator()
    or admin.fn_can_manage_user_organization(p_organization_id, case when p_status then 'CREATE' else 'UPDATE' end)
  ) then
    raise exception 'You do not have permission to manage organization owner designations.';
  end if;
  if not exists (
    select 1 from admin.user_organization m
    where m.user_id = p_user_id and m.organization_id = p_organization_id and m.status
  ) then
    raise exception 'The designated owner must have an active membership in the organization.';
  end if;
  -- Do not turn a routine replacement into an unrecoverable customer-admin outage. A replacement
  -- must be designated first; the explicit operator recovery path is deliberately not this UI
  -- function. The check and write share this transaction, so two concurrent removals cannot both
  -- succeed after the designation rows are locked below.
  if not p_status then
    perform 1 from admin.organization_owner_designation
    where organization_id = p_organization_id and status
    for update;
    if (select count(*) from admin.organization_owner_designation
        where organization_id = p_organization_id and status) <= 1 then
      raise exception 'Refusing to remove the last active organization owner. Designate a replacement first.';
    end if;
  end if;

  insert into admin.organization_owner_designation (
    organization_id, user_id, status, designated_by_user_id, designated_at, removed_by_user_id, removed_at, updated_at
  ) values (
    p_organization_id, p_user_id, p_status, v_caller, now(),
    case when p_status then null else v_caller end,
    case when p_status then null else now() end,
    now()
  )
  on conflict (organization_id, user_id) do update
  set status = excluded.status,
      designated_by_user_id = case when excluded.status then v_caller else organization_owner_designation.designated_by_user_id end,
      designated_at = case when excluded.status then now() else organization_owner_designation.designated_at end,
      removed_by_user_id = case when excluded.status then null else v_caller end,
      removed_at = case when excluded.status then null else now() end,
      updated_at = now()
  returning * into v_result;
  return v_result;
end
$function$;

create or replace function admin.fn_root_organization_owner_contacts()
returns table (
  organization_id bigint,
  organization_name text,
  organization_code text,
  user_id bigint,
  display_name text,
  email text,
  designated_at timestamptz
)
language sql
stable
security definer
set search_path = admin, pg_temp
as $function$
  select d.organization_id, o.organization_name, o.organization_code,
         u.user_id, u.display_name, u.email, d.designated_at
  from admin.organization_owner_designation d
  join admin.app_user u on u.user_id = d.user_id and u.status = true
  join admin.organization o on o.organization_id = d.organization_id and o.status = true
  where d.status = true
    and admin.fn_is_confirmed_administrator()
  order by d.organization_id, u.display_name, u.user_id;
$function$;

revoke all on function admin.fn_set_organization_owner_designation(bigint,bigint,boolean) from public, anon, service_role;
grant execute on function admin.fn_set_organization_owner_designation(bigint,bigint,boolean) to authenticated;
revoke all on function admin.fn_root_organization_owner_contacts() from public, anon, service_role;
grant execute on function admin.fn_root_organization_owner_contacts() to authenticated;

-- Membership and role-assignment state are deliberately separate.  A disabled membership
-- removes every active assignment in that organization but does not retire the shared identity;
-- a role deactivation affects only that role.  Neither operation is a browser table write.
create or replace function admin.fn_set_user_organization_membership_status(
  p_user_id bigint,
  p_organization_id bigint,
  p_status boolean
)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_user_id is null or p_organization_id is null then raise exception 'User and organization are required.'; end if;
  if not admin.fn_can_manage_user_organization(p_organization_id, case when p_status then 'CREATE' else 'UPDATE' end) then
    raise exception 'You do not have permission to manage this organization membership.';
  end if;
  if not exists (select 1 from admin.app_user where user_id = p_user_id and status) then
    raise exception 'The selected app user is inactive or does not exist.';
  end if;
  if p_status then
    insert into admin.user_organization (user_id, organization_id, is_primary, status)
    values (p_user_id, p_organization_id, false, true)
    on conflict (user_id, organization_id) do update set status = true;
  else
    update admin.user_organization set status = false
    where user_id = p_user_id and organization_id = p_organization_id and status;
    -- A disabled organization cannot leave its cached roles active. This does not affect roles
    -- in the user's other organizations and therefore cannot globally disable a shared identity.
    update admin.user_role set status = false
    where user_id = p_user_id and organization_id = p_organization_id and status;
  end if;
end
$function$;

create or replace function admin.fn_set_user_role_assignment_status(
  p_user_id bigint,
  p_organization_id bigint,
  p_role_id bigint,
  p_status boolean
)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
declare
  v_is_global_admin boolean;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_user_id is null or p_organization_id is null or p_role_id is null then raise exception 'User, organization, and role are required.'; end if;
  if not admin.fn_can_manage_user_organization(p_organization_id, 'UPDATE') then
    raise exception 'You do not have permission to manage this role assignment.';
  end if;
  select role_code = 'ADMIN' into v_is_global_admin from admin.role where role_id = p_role_id;
  if v_is_global_admin and not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may change an ADMIN assignment.';
  end if;
  if v_is_global_admin and not p_status and (
    select count(distinct user_id) from admin.user_role
    where role_id = p_role_id and status
  ) <= 1 then
    raise exception 'Refusing to deactivate the last active System Administrator.';
  end if;
  if p_status and not exists (
    select 1 from admin.user_organization
    where user_id = p_user_id and organization_id = p_organization_id and status
  ) then
    raise exception 'An active organization membership is required before a role can be activated.';
  end if;
  update admin.user_role set status = p_status
  where user_id = p_user_id and organization_id = p_organization_id and role_id = p_role_id
    and status is distinct from p_status;
  if not found then
    raise exception 'The requested role assignment does not exist or is already in that state.';
  end if;
end
$function$;

revoke all on function admin.fn_set_user_organization_membership_status(bigint,bigint,boolean) from public, anon, service_role;
grant execute on function admin.fn_set_user_organization_membership_status(bigint,bigint,boolean) to authenticated;
revoke all on function admin.fn_set_user_role_assignment_status(bigint,bigint,bigint,boolean) from public, anon, service_role;
grant execute on function admin.fn_set_user_role_assignment_status(bigint,bigint,bigint,boolean) to authenticated;

create table if not exists admin.user_creation_request_assignment (
  user_creation_request_assignment_id bigint generated always as identity primary key,
  user_creation_request_id bigint not null references admin.user_creation_request(user_creation_request_id) on delete restrict,
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  application_id bigint not null references admin.application(application_id) on delete restrict,
  role_id bigint not null references admin.role(role_id) on delete restrict,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint uq_user_creation_request_assignment_pair unique (user_creation_request_id, organization_id, application_id, role_id)
);

comment on table admin.user_creation_request_assignment is
  'Exact requested organization/application/role pairs for one identity request. D1 writes this collection only through protected request workflows; it is never inferred as a cross product of independent application and role arrays.';

create index if not exists idx_user_creation_request_assignment_request
  on admin.user_creation_request_assignment (user_creation_request_id);
create index if not exists idx_user_creation_request_assignment_scope
  on admin.user_creation_request_assignment (organization_id, application_id, role_id)
  where status;

create table if not exists admin.user_creation_request_status_history (
  user_creation_request_status_history_id bigint generated always as identity primary key,
  user_creation_request_id bigint not null references admin.user_creation_request(user_creation_request_id) on delete restrict,
  previous_status text,
  next_status text not null,
  changed_by_user_id bigint references admin.app_user(user_id) on delete restrict,
  changed_at timestamptz not null default now(),
  reason text,
  correlation_id text,
  constraint chk_user_creation_request_status_history_next check (
    next_status in ('Draft', 'Submitted', 'Approved', 'Rejected', 'Provisioned', 'Invitation Sent', 'Invitation Cancelled', 'Activated', 'Retired')
  )
);

comment on table admin.user_creation_request_status_history is
  'Append-only D1 workflow history. Actor and status are written by protected server-side transition functions, never accepted as browser authority.';

create index if not exists idx_user_creation_request_status_history_request
  on admin.user_creation_request_status_history (user_creation_request_id, changed_at);

-- Preserve legacy scalar requests as one exact pair where both values were present. Rows with a
-- missing scalar application or role remain historical records; the new workflow does not invent
-- a grant for them.
insert into admin.user_creation_request_assignment (
  user_creation_request_id, organization_id, application_id, role_id, status
)
select r.user_creation_request_id, r.requested_organization_id, r.requested_application_id, r.requested_role_id, true
from admin.user_creation_request r
where r.requested_application_id is not null
  and r.requested_role_id is not null
on conflict (user_creation_request_id, organization_id, application_id, role_id) do nothing;

insert into admin.user_creation_request_status_history (
  user_creation_request_id, previous_status, next_status, changed_by_user_id, changed_at, reason
)
select r.user_creation_request_id,
       null,
       r.status,
       coalesce(r.provisioned_by_user_id, r.approved_by_user_id, r.rejected_by_user_id, r.requested_by_user_id),
       coalesce(r.provisioned_at, r.approved_at, r.requested_at, r.created_at, now()),
       'Legacy status captured during normalized workflow migration.'
from admin.user_creation_request r
where not exists (
  select 1
  from admin.user_creation_request_status_history h
  where h.user_creation_request_id = r.user_creation_request_id
);

create or replace function admin.fn_user_creation_request_record_status_history()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
begin
  if new.status is distinct from old.status then
    insert into admin.user_creation_request_status_history (
      user_creation_request_id, previous_status, next_status, changed_by_user_id, changed_at, reason
    ) values (
      new.user_creation_request_id,
      old.status,
      new.status,
      admin.fn_caller_user_id(),
      now(),
      case when new.status = 'Rejected' then new.rejection_reason else null end
    );
  end if;
  return new;
end
$function$;

drop trigger if exists trg_user_creation_request_record_status_history on admin.user_creation_request;
create trigger trg_user_creation_request_record_status_history
  after update of status on admin.user_creation_request
  for each row execute function admin.fn_user_creation_request_record_status_history();

alter table admin.user_creation_request_assignment enable row level security;
alter table admin.user_creation_request_status_history enable row level security;

revoke all on admin.user_creation_request_assignment from anon, authenticated;
revoke all on admin.user_creation_request_status_history from anon, authenticated;
grant select on admin.user_creation_request_assignment, admin.user_creation_request_status_history to authenticated;

-- A child record inherits visibility only from its parent request. This does not create a new
-- reviewer audience and cannot reveal a request a caller cannot already select under the D1
-- request policy.
drop policy if exists user_creation_request_assignment_select on admin.user_creation_request_assignment;
create policy user_creation_request_assignment_select
  on admin.user_creation_request_assignment for select to authenticated
  using (
    exists (
      select 1 from admin.user_creation_request r
      where r.user_creation_request_id = user_creation_request_assignment.user_creation_request_id
    )
  );

drop policy if exists user_creation_request_status_history_select on admin.user_creation_request_status_history;
create policy user_creation_request_status_history_select
  on admin.user_creation_request_status_history for select to authenticated
  using (
    exists (
      select 1 from admin.user_creation_request r
      where r.user_creation_request_id = user_creation_request_status_history.user_creation_request_id
    )
  );

revoke all on function admin.fn_user_creation_request_record_status_history() from public;
revoke all on function admin.fn_user_creation_request_record_status_history() from anon;
revoke all on function admin.fn_user_creation_request_record_status_history() from authenticated;
revoke all on function admin.fn_user_creation_request_record_status_history() from service_role;

-- Submit one request with one or more exact assignment pairs. This is deliberately a new RPC:
-- the existing scalar submit RPC stays available for callers that have not migrated yet. The
-- actor is always derived from auth.uid(); neither a requester id nor an approval state is an
-- input. D2 remains the authority for organization scope, entitlement, and role validity.
create or replace function admin.fn_submit_user_creation_request_with_assignments(
  p_first_name text,
  p_last_name text,
  p_display_name text,
  p_personal_email text,
  p_work_email text,
  p_phone text,
  p_address text,
  p_manager_user_id bigint,
  p_requested_start_date date,
  p_assignments jsonb
)
returns admin.user_creation_request
language plpgsql
security definer
set search_path = admin, pg_temp
as $function$
declare
  v_caller_user_id bigint;
  v_request admin.user_creation_request;
  v_assignment record;
  v_first_assignment record;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then
    raise exception 'No active app user found for the caller.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' or coalesce(btrim(p_last_name), '') = ''
     or coalesce(btrim(p_display_name), '') = '' or coalesce(btrim(p_personal_email), '') = '' then
    raise exception 'First name, last name, display name, and personal email are required.';
  end if;
  if jsonb_typeof(p_assignments) <> 'array' or jsonb_array_length(p_assignments) = 0 then
    raise exception 'At least one organization/application/role assignment is required.';
  end if;

  select a.organization_id, a.application_id, a.role_id
    into v_first_assignment
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  limit 1;
  if v_first_assignment.organization_id is null or v_first_assignment.application_id is null or v_first_assignment.role_id is null then
    raise exception 'Every requested assignment must include an organization, application, and role.';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
    group by a.organization_id, a.application_id, a.role_id
    having count(*) > 1
  ) then
    raise exception 'Duplicate organization/application/role assignments are not allowed.';
  end if;

  for v_assignment in
    select a.organization_id, a.application_id, a.role_id
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  loop
    if v_assignment.organization_id is null or v_assignment.application_id is null or v_assignment.role_id is null then
      raise exception 'Every requested assignment must include an organization, application, and role.';
    end if;
    if not exists (
      select 1 from admin.fn_authorized_organizations() s
      where s.organization_id = v_assignment.organization_id
    ) or not admin.fn_has_interface_privilege_in_org(v_assignment.organization_id, array['USER_CREATION_REQUESTS'], 'CREATE') then
      raise exception 'You do not have permission to submit a user creation request for the selected organization.';
    end if;
    if not admin.fn_effective_organization_application(v_assignment.organization_id, v_assignment.application_id) then
      raise exception 'The selected application is not effectively provisioned to the selected organization.';
    end if;
    if not exists (
      select 1 from admin.role r
      where r.role_id = v_assignment.role_id
        and r.status = true
        and r.role_code <> 'ADMIN'
        and (r.organization_id is null or r.organization_id = v_assignment.organization_id)
        and (r.application_id is null or r.application_id = v_assignment.application_id)
    ) then
      raise exception 'The selected role is not assignable in the selected organization and application.';
    end if;
  end loop;

  if p_manager_user_id is not null and not exists (
    select 1
    from admin.user_organization m
    where m.user_id = p_manager_user_id
      and m.organization_id = v_first_assignment.organization_id
      and m.status = true
  ) then
    raise exception 'The selected manager is not active in the requested organization.';
  end if;

  if exists (
    select 1 from admin.user_creation_request r
    where r.requested_organization_id = v_first_assignment.organization_id
      and lower(btrim(r.personal_email)) = lower(btrim(p_personal_email))
      and r.status not in ('Rejected', 'Retired', 'Activated')
  ) then
    raise exception 'There is already an open user creation request for this email in the selected organization.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status
  ) values (
    v_first_assignment.organization_id, v_first_assignment.application_id, v_first_assignment.role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted'
  ) returning * into v_request;

  insert into admin.user_creation_request_assignment (
    user_creation_request_id, organization_id, application_id, role_id, status
  )
  select v_request.user_creation_request_id, a.organization_id, a.application_id, a.role_id, true
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint);

  insert into admin.user_creation_request_status_history (
    user_creation_request_id, previous_status, next_status, changed_by_user_id, changed_at
  ) values (
    v_request.user_creation_request_id, null, 'Submitted', v_caller_user_id, now()
  );

  return v_request;
end
$function$;

revoke all on function admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb) from public;
revoke all on function admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb) from anon;
revoke all on function admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb) from service_role;
grant execute on function admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb) to authenticated;

do $postcondition$
declare
  v_index_exists boolean;
begin
  select exists (
    select 1 from pg_indexes
    where schemaname = 'admin'
      and indexname = 'uq_app_user_auth_user_id_not_null'
      and indexdef like '%WHERE (auth_user_id IS NOT NULL)%'
  ) into v_index_exists;
  if not v_index_exists then
    raise exception 'D1 postcondition failed: the partial unique Auth-link index is absent or has the wrong predicate.';
  end if;
  if to_regclass('admin.user_creation_request_assignment') is null
     or to_regclass('admin.user_creation_request_status_history') is null
     or to_regprocedure('admin.fn_user_creation_request_record_status_history()') is null
     or to_regprocedure('admin.fn_submit_user_creation_request_with_assignments(text,text,text,text,text,text,text,bigint,date,jsonb)') is null then
    raise exception 'D1 postcondition failed: normalized request workflow objects are incomplete.';
  end if;
  if to_regprocedure('admin.fn_set_user_organization_membership_status(bigint,bigint,boolean)') is null
     or to_regprocedure('admin.fn_set_user_role_assignment_status(bigint,bigint,bigint,boolean)') is null then
    raise exception 'D1 postcondition failed: protected membership writers are missing.';
  end if;
  if to_regprocedure('admin.fn_root_organization_owner_contacts()') is null then
    raise exception 'D1 postcondition failed: Root owner-contact projection is missing.';
  end if;
end
$postcondition$;

notify pgrst, 'reload schema';
commit;

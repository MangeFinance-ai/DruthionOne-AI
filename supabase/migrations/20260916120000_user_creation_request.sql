-- Druthion One -- User Creation Request workflow (DTS Core / MFIN access-hierarchy spec, section 7).
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- "Only DTS Core/System Administrators create platform App User identities.
--  Product administrators, such as MFIN Administrator, must submit a User
--  Creation Request. They do not directly create a platform identity."
--
-- Today AppUserForm lets anyone holding APP_USERS:CREATE insert a row into
-- app_user directly. This migration does not touch that path (auditing and
-- possibly narrowing it is a separate, reviewed change -- see the delivery
-- report this migration shipped with). It adds the REQUEST path alongside it:
-- a product administrator submits a request, a confirmed System Administrator
-- (fn_is_confirmed_administrator -- the same definition already used for
-- every other global-configuration write in this schema) approves or rejects
-- it, and only approval lets a SEPARATE, explicit action create the app_user
-- row -- with the REQUESTED organization, not the approver's own, so a
-- root/hub administrator provisioning a different entity's user never
-- accidentally creates it in their own organization (see PART 6).
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  Creates user_creation_request with exactly the fields the spec
--           lists, plus created_app_user_id (not in the spec's field list,
--           but structurally required: it is the only way to know which
--           app_user row a Provisioned request produced, for the invitation
--           step and for the grid's own drill-through).
--   PART 3  Indexes + a partial unique guard against two open requests for
--           the same personal_email at once.
--   PART 4  Enables RLS: SELECT only, for the requester, their named manager,
--           or a confirmed administrator. No INSERT/UPDATE/DELETE policy is
--           created -- every write goes through the SECURITY DEFINER
--           functions in PART 5/6, exactly like password_admin_audit already
--           does for its own audit trail (see access_control_workspace.sql).
--   PART 5  fn_submit_user_creation_request -- the only way to create a row.
--           Validates the organization exists, the requested application (if
--           any) is actually provisioned to that organization, the requested
--           role (if any) belongs to that organization/application or is a
--           global template, and the manager (if any) is a real active app
--           user. Requires USER_CREATION_REQUESTS:CREATE.
--   PART 6  fn_approve_user_creation_request / fn_reject_user_creation_request
--           / fn_provision_app_user_from_request -- confirmed-administrator
--           only, each enforcing the one legal prior status. Provisioning
--           creates the app_user row explicitly with organization_id =
--           requested_organization_id (never a caller-derived default) and
--           assigns NO role/grant -- section 8 of the spec is explicit that
--           initial users receive no interfaces by default; role assignment
--           is a separate, later action once the user has activated.
--   PART 7  Registers the USER_CREATION_REQUESTS interface under
--           Administration -> Access Control, converging exactly like every
--           other interface registration in this schema (insert-if-missing,
--           then update to the canonical shape).
--   PART 8  Closing assertions.
--
-- Deliberately NOT in this migration: the Invitation Sent / Activated /
-- Retired status transitions. Invitation Sent is set by a new Edge Function
-- (provision-app-user, service-role only, mirrors set-temporary-password)
-- once it has actually called the Supabase Admin invite API -- there is
-- nothing for a database migration to assert about an external email being
-- sent. Activated and Retired have no unambiguous server-side trigger yet
-- (first real sign-in; app_user retirement) and are left for a follow-up
-- rather than wired to a guess.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916120000_user_creation_request_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.organization') is null then raise exception 'admin.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.application') is null then raise exception 'admin.application does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.role') is null then raise exception 'admin.role does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.app_user') is null then raise exception 'admin.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('admin.organization_application') is null then raise exception 'admin.organization_application does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_caller_user_id()') is null then raise exception 'fn_caller_user_id() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('admin.fn_has_any_interface_privilege(text[], text)') is null then raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.'; end if;
end $$;

-- ============================================================================
-- PART 2 -- Table.
-- ============================================================================
create table if not exists admin.user_creation_request (
  user_creation_request_id bigint generated always as identity primary key,

  requested_organization_id bigint not null references admin.organization (organization_id),
  requested_application_id  bigint references admin.application (application_id),
  requested_role_id         bigint references admin.role (role_id),

  first_name    text not null,
  last_name     text not null,
  display_name  text not null,
  personal_email text not null,
  work_email    text,
  phone         text,
  address       text,

  manager_user_id       bigint references admin.app_user (user_id),
  requested_start_date  date,

  requested_by_user_id bigint not null references admin.app_user (user_id),
  requested_at          timestamptz not null default now(),

  approved_by_user_id bigint references admin.app_user (user_id),
  approved_at          timestamptz,

  rejected_by_user_id bigint references admin.app_user (user_id),
  rejection_reason     text,

  provisioned_by_user_id bigint references admin.app_user (user_id),
  provisioned_at          timestamptz,
  -- Not in the spec's field list, but structurally required: the only link from a Provisioned
  -- request to the app_user row it produced. Needed for the invitation step and the grid's
  -- drill-through -- see the note at the top of this file.
  created_app_user_id     bigint references admin.app_user (user_id),

  status text not null default 'Draft',

  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint chk_user_creation_request_status check (
    status in ('Draft', 'Submitted', 'Approved', 'Rejected', 'Provisioned', 'Invitation Sent', 'Activated', 'Retired')
  ),
  constraint chk_user_creation_request_rejection_reason check (
    status <> 'Rejected' or (rejection_reason is not null and btrim(rejection_reason) <> '')
  )
);

comment on table admin.user_creation_request is
  'Manager/product-administrator request to create a platform App User identity. Only a confirmed System Administrator (fn_is_confirmed_administrator) may approve and provision -- see fn_submit_user_creation_request / fn_approve_user_creation_request / fn_reject_user_creation_request / fn_provision_app_user_from_request. No row here is ever hard-deleted; a superseded or withdrawn request is retired, not removed.';

drop trigger if exists trg_user_creation_request_touch_updated_at on admin.user_creation_request;
create or replace function admin.fn_user_creation_request_touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;
create trigger trg_user_creation_request_touch_updated_at
  before update on admin.user_creation_request
  for each row
  execute function admin.fn_user_creation_request_touch_updated_at();

-- ============================================================================
-- PART 3 -- Indexes + duplicate-open-request guard.
-- ============================================================================
create index if not exists idx_user_creation_request_organization on admin.user_creation_request (requested_organization_id);
create index if not exists idx_user_creation_request_status on admin.user_creation_request (status);
create index if not exists idx_user_creation_request_requested_by on admin.user_creation_request (requested_by_user_id);
create index if not exists idx_user_creation_request_manager on admin.user_creation_request (manager_user_id);

create unique index if not exists uq_user_creation_request_open_email
  on admin.user_creation_request (lower(personal_email))
  where status not in ('Rejected', 'Retired', 'Provisioned');

-- ============================================================================
-- PART 4 -- RLS: SELECT only. Every write goes through PART 5/6's functions.
-- ============================================================================
alter table admin.user_creation_request enable row level security;

grant select on admin.user_creation_request to authenticated;

drop policy if exists user_creation_request_select on admin.user_creation_request;
create policy user_creation_request_select on admin.user_creation_request for select to authenticated
  using (
    admin.fn_is_confirmed_administrator()
    or requested_by_user_id = admin.fn_caller_user_id()
    or manager_user_id = admin.fn_caller_user_id()
  );

-- ============================================================================
-- PART 5 -- Submit. The only way to create a row.
-- ============================================================================
create or replace function admin.fn_submit_user_creation_request(
  p_requested_organization_id bigint,
  p_requested_application_id bigint,
  p_requested_role_id bigint,
  p_first_name text,
  p_last_name text,
  p_display_name text,
  p_personal_email text,
  p_work_email text,
  p_phone text,
  p_address text,
  p_manager_user_id bigint,
  p_requested_start_date date
)
returns admin.user_creation_request
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if not admin.fn_has_any_interface_privilege(array['USER_CREATION_REQUESTS'], 'CREATE') then
    raise exception 'You do not have permission to submit user creation requests.';
  end if;

  if p_requested_organization_id is null then raise exception 'Organization is required.'; end if;
  if not exists (select 1 from admin.organization where organization_id = p_requested_organization_id and status = true) then
    raise exception 'The selected organization does not exist or is inactive.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' then raise exception 'First name is required.'; end if;
  if coalesce(btrim(p_last_name), '') = '' then raise exception 'Last name is required.'; end if;
  if coalesce(btrim(p_display_name), '') = '' then raise exception 'Display name is required.'; end if;
  if coalesce(btrim(p_personal_email), '') = '' then raise exception 'Personal email is required.'; end if;

  if p_requested_application_id is not null and not exists (
    select 1 from admin.organization_application
    where organization_id = p_requested_organization_id and application_id = p_requested_application_id and status = true
  ) then
    raise exception 'The selected application is not provisioned to the selected organization.';
  end if;

  if p_requested_role_id is not null and not exists (
    select 1 from admin.role
    where role_id = p_requested_role_id and status = true
      and (organization_id is null or organization_id = p_requested_organization_id)
      and (p_requested_application_id is null or application_id = p_requested_application_id)
  ) then
    raise exception 'The selected role does not belong to the selected organization and application.';
  end if;

  if p_manager_user_id is not null and not exists (select 1 from admin.app_user where user_id = p_manager_user_id and status = true) then
    raise exception 'The selected manager was not found or is inactive.';
  end if;

  if exists (
    select 1 from admin.user_creation_request
    where lower(personal_email) = lower(btrim(p_personal_email))
      and status not in ('Rejected', 'Retired', 'Provisioned')
  ) then
    raise exception 'There is already an open user creation request for this email address.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted'
  )
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date) from public;
grant execute on function admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date) to authenticated;

-- ============================================================================
-- PART 6 -- Approve / Reject / Provision. Confirmed-administrator only.
-- ============================================================================
create or replace function admin.fn_approve_user_creation_request(p_request_id bigint)
returns admin.user_creation_request
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may approve user creation requests.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Submitted' then
    raise exception 'Only a Submitted request can be approved (this one is %).', v_row.status;
  end if;

  update admin.user_creation_request
  set status = 'Approved', approved_by_user_id = v_caller_user_id, approved_at = now()
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function admin.fn_approve_user_creation_request(bigint) from public;
grant execute on function admin.fn_approve_user_creation_request(bigint) to authenticated;

create or replace function admin.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
returns admin.user_creation_request
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may reject user creation requests.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'A rejection reason is required.'; end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status not in ('Submitted', 'Approved') then
    raise exception 'Only a Submitted or Approved request can be rejected (this one is %).', v_row.status;
  end if;

  update admin.user_creation_request
  set status = 'Rejected', rejected_by_user_id = v_caller_user_id, rejection_reason = btrim(p_reason)
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function admin.fn_reject_user_creation_request(bigint, text) from public;
grant execute on function admin.fn_reject_user_creation_request(bigint, text) to authenticated;

-- Creates the app_user row itself, explicitly at the REQUESTED organization -- never the
-- approver's own (app_user.organization_id's column DEFAULT is fn_caller_organization_id(), which
-- would silently put a root/hub administrator's approval of a Vignix request into their own LLC
-- organization instead; this function sets the column explicitly and never relies on that
-- default). Assigns no role/grant -- section 8 of the spec: initial users get no interfaces by
-- default, access is assigned after activation, as a separate action.
create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row admin.user_creation_request;
  v_login_email text;
  v_new_user_id bigint;
begin
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();

  select * into v_row from admin.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login_email := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));

  if exists (select 1 from admin.app_user where lower(email) = v_login_email) then
    raise exception 'An app user with this email already exists.';
  end if;

  insert into admin.app_user (organization_id, email, display_name, first_name, last_name, status)
  values (v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true)
  returning user_id into v_new_user_id;

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$$;

revoke all on function admin.fn_provision_app_user_from_request(bigint) from public;
grant execute on function admin.fn_provision_app_user_from_request(bigint) to authenticated;

-- ============================================================================
-- PART 7 -- Register the USER_CREATION_REQUESTS interface under Administration
-- -> Access Control, converging exactly like every other interface
-- registration in this schema (insert-if-missing, then update to shape).
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
begin
  select application_id into strict v_application_id
  from admin.application where application_code = 'ROOT' and status = true;

  select module_id into strict v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
     interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, null, 'USER_CREATION_REQUESTS', 'User Creation Requests',
         'Request, approve and provision new App User identities.', 'PAGE', '/admin/user-creation-requests',
         'admin.user_creation_requests', true, 65, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id and interface_code = 'USER_CREATION_REQUESTS'
  );

  update admin.application_interface
  set parent_interface_id = null, interface_name = 'User Creation Requests',
      interface_description = 'Request, approve and provision new App User identities.', interface_type = 'PAGE',
      route = '/admin/user-creation-requests', component_key = 'admin.user_creation_requests',
      is_navigable = true, display_order = 65, status = true
  where application_id = v_application_id and module_id = v_module_id and interface_code = 'USER_CREATION_REQUESTS';
end $$;

-- ============================================================================
-- PART 8 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regclass('admin.user_creation_request') is null then
    raise exception 'FAIL: admin.user_creation_request was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_submit_user_creation_request.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_approve_user_creation_request(bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_approve_user_creation_request.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_reject_user_creation_request(bigint, text)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_reject_user_creation_request.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_provision_app_user_from_request(bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_provision_app_user_from_request.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'USER_CREATION_REQUESTS' and status = true) then
    raise exception 'FAIL: USER_CREATION_REQUESTS interface was not registered.';
  end if;
  raise notice 'user_creation_request ready: submit/approve/reject/provision functions granted, RLS is SELECT-only, USER_CREATION_REQUESTS interface registered.';
end $$;

commit;

notify pgrst, 'reload schema';

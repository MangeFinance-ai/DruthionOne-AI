-- Druthion One -- recreate the user_creation_request workflow functions under admin.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Reported live: an Organization Admin submitting the "Create App User" form gets a generic
-- "Unable to create app user. Please try again." The real backend error:
--   Could not find the function admin.fn_submit_user_creation_request(p_address, p_display_name,
--   p_first_name, p_last_name, p_manager_user_id, p_personal_email, p_phone,
--   p_requested_application_id, p_requested_organization_id, p_requested_role_id,
--   p_requested_start_date, p_work_email) in the schema cache
--
-- Confirmed live (pg_proc / information_schema.routines+parameters, every schema): none of
-- fn_submit_user_creation_request, fn_approve_user_creation_request,
-- fn_reject_user_creation_request, or fn_provision_app_user_from_request exist anywhere -- not
-- under admin, not under admin, not under any other schema. Same class of gap as
-- fn_move_organization_sibling and fn_save_organization_application, closed earlier this session:
-- supabase/migrations/20260916120000_user_creation_request.sql defines the whole family, but
-- targets the pre-split admin schema and was never applied to this project.
--
-- admin.user_creation_request ITSELF already exists, with exactly the columns and constraints
-- that migration's original design describes (confirmed via information_schema.columns and
-- pg_constraint) -- NOT the later, still-unapplied admin-schema evolution in
-- 20260926100000_secure_user_activation.sql, which depends on a user_invitation table,
-- user_activation_event table, and app_user.account_state/invitation_email columns that do not
-- exist in this database in any schema. Recreating fn_provision_app_user_from_request against
-- that unapplied design would fail outright. The functions below are re-pointed from the
-- ORIGINAL (20260916120000) admin bodies to admin, matching the table that is actually
-- live.
--
-- RLS is already enabled on admin.user_creation_request (relrowsecurity = true) but has ZERO
-- policies, so table reads are currently blocked entirely regardless of this migration -- this
-- also adds the originally-intended SELECT policy (requester, named manager, or a confirmed
-- administrator) so the request list page can function once submission works.
--
-- ============================================================================
-- ONE INTENTIONAL BEHAVIOR CHANGE FROM THE ORIGINAL MIGRATION TEXT
-- ============================================================================
-- The original fn_submit_user_creation_request authorized the caller with the org-AGNOSTIC
-- fn_has_any_interface_privilege(['USER_CREATION_REQUESTS'], 'CREATE') -- "does the caller hold
-- this privilege in ANY of their own organizations" -- with no check that the specific
-- p_requested_organization_id being submitted for is one they actually have standing in. That
-- would let an Organization A administrator submit a request naming Organization B's id, and
-- would let Platform Root submit one naming any ordinary customer organization -- exactly the
-- cross-tenant escalation class 20260926110000_user_role_organization_binding.sql and
-- 20260926130000_platform_root_tenant_scope_boundary.sql already closed elsewhere. Replaced with
-- admin.fn_can_access_organization(p_requested_organization_id) AND
-- admin.fn_has_interface_privilege_in_org(p_requested_organization_id, [...], 'CREATE') -- the
-- caller must hold the privilege SPECIFICALLY in the organization being requested for. Because
-- fn_effective_interface_privileges' administrator arm only auto-grants when the target
-- organization is Druthion Platform Operations, this also naturally keeps Platform Root from
-- submitting a request for an ordinary customer organization, without any new special case.
--
-- fn_approve_user_creation_request / fn_reject_user_creation_request /
-- fn_provision_app_user_from_request are UNCHANGED in authorization shape (confirmed
-- System Administrator only, unconditionally) -- that is this workflow's actual design, per the
-- table's own comment: an authorized manager can only ever SUBMIT a request for their own
-- organization (now enforced above); only a confirmed administrator may then approve and
-- provision it. This is not the same thing as Platform Root unilaterally creating an ordinary
-- customer user -- the request itself was already gated at submission.
--
-- fn_provision_app_user_from_request additionally supplies admin.app_user.user_code, a NOT NULL
-- column with no default in this database (not present in the original migration's simpler
-- app_user shape) -- using the exact 'USR' || 6-digit-zero-padded-id convention already live on
-- every existing app_user row.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260926160000_restore_user_creation_request_functions_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.user_creation_request') is null then
    raise exception 'admin.user_creation_request does not exist. Nothing was changed.';
  end if;
  if to_regclass('admin.organization') is null or to_regclass('admin.application') is null
     or to_regclass('admin.role') is null or to_regclass('admin.app_user') is null
     or to_regclass('admin.organization_application') is null then
    raise exception 'A required admin table is missing. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'admin.fn_caller_user_id() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'admin.fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_access_organization(bigint)') is null then
    raise exception 'admin.fn_can_access_organization(bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint, text[], text)') is null then
    raise exception 'admin.fn_has_interface_privilege_in_org(bigint, text[], text) does not exist. Nothing was changed.';
  end if;
  if not (select relrowsecurity from pg_class where oid = 'admin.user_creation_request'::regclass) then
    raise exception 'RLS is not enabled on admin.user_creation_request. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)') is not null then
    raise exception 'admin.fn_submit_user_creation_request already exists. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- RLS: SELECT only. Every write goes through PART 2/3's functions.
-- ============================================================================
grant select on admin.user_creation_request to authenticated;

drop policy if exists user_creation_request_select on admin.user_creation_request;
create policy user_creation_request_select on admin.user_creation_request for select to authenticated
  using (
    admin.fn_is_confirmed_administrator()
    or requested_by_user_id = admin.fn_caller_user_id()
    or manager_user_id = admin.fn_caller_user_id()
  );

-- ============================================================================
-- PART 2 -- Submit. The only way to create a row. See header for the org-scoping change from
-- the original migration text.
-- ============================================================================
create function admin.fn_submit_user_creation_request(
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

  if p_requested_organization_id is null then raise exception 'Organization is required.'; end if;
  if not (
    admin.fn_can_access_organization(p_requested_organization_id)
    and admin.fn_has_interface_privilege_in_org(p_requested_organization_id, array['USER_CREATION_REQUESTS'], 'CREATE')
  ) then
    raise exception 'You do not have permission to submit user creation requests for this organization.';
  end if;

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
-- PART 3 -- Approve / Reject / Provision. Confirmed-administrator only -- unchanged shape from
-- the original migration text (see header).
-- ============================================================================
create function admin.fn_approve_user_creation_request(p_request_id bigint)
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

create function admin.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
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
-- approver's own. Assigns no role/grant: initial users get no interfaces by default, access is
-- assigned after activation, as a separate action.
create function admin.fn_provision_app_user_from_request(p_request_id bigint)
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
  v_sequence text;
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

  -- admin.app_user.user_code is NOT NULL with no default in this database (not present in the
  -- original migration's simpler app_user shape) -- the id must be known BEFORE the insert so
  -- user_code can be supplied in the same statement; a follow-up UPDATE cannot work, since the
  -- INSERT itself would already have failed the NOT NULL constraint. Uses the live USRxxxxxx
  -- convention already on every existing row.
  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_new_user_id := nextval(v_sequence);

  insert into admin.app_user (user_id, organization_id, email, display_name, first_name, last_name, status, user_code)
  overriding system value
  values (v_new_user_id, v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true, 'USR' || lpad(v_new_user_id::text, 6, '0'));

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$$;

revoke all on function admin.fn_provision_app_user_from_request(bigint) from public;
grant execute on function admin.fn_provision_app_user_from_request(bigint) to authenticated;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)') is null then
    raise exception 'POST-CONDITION FAILED: fn_submit_user_creation_request was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_submit_user_creation_request.';
  end if;
  if to_regprocedure('admin.fn_approve_user_creation_request(bigint)') is null then
    raise exception 'POST-CONDITION FAILED: fn_approve_user_creation_request was not created.';
  end if;
  if to_regprocedure('admin.fn_reject_user_creation_request(bigint, text)') is null then
    raise exception 'POST-CONDITION FAILED: fn_reject_user_creation_request was not created.';
  end if;
  if to_regprocedure('admin.fn_provision_app_user_from_request(bigint)') is null then
    raise exception 'POST-CONDITION FAILED: fn_provision_app_user_from_request was not created.';
  end if;
  if (select count(*) from pg_policies where schemaname = 'admin' and tablename = 'user_creation_request') <> 1 then
    raise exception 'POST-CONDITION FAILED: expected exactly 1 RLS policy on admin.user_creation_request.';
  end if;
  if not has_table_privilege('authenticated', 'admin.user_creation_request', 'SELECT') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot select admin.user_creation_request.';
  end if;

  raise notice 'user_creation_request workflow ready under admin: submit/approve/reject/provision granted, RLS SELECT policy in place.';
end $$;

commit;

notify pgrst, 'reload schema';

-- Druthion One / MFIN
-- Access Control workspace: registers the Access Control child interfaces (and
-- backfills existing Administrator holders), adds transactional RPCs for bulk
-- assignment, atomic role-grant editing, atomic custom-role creation, and
-- self-profile updates, closes two impersonation guard gaps, and rolls out
-- table-specific Row Level Security across every previously-unprotected table.
--
-- Schema: admin. Mirrors the conventions of
-- supabase/migrations/20260904120000_add_impersonation_and_privilege_matrix.sql.
--
-- Idempotent: every statement guards itself. Reversible: see
-- supabase/rollbacks/20260906150000_access_control_workspace_rollback.sql
--
-- CORRECTED TWICE after review:
--  (1st pass) RLS SELECT on app_user/user_role was too broad ("any active
--  app_user" -- everyone could read everyone), fn_assign_access didn't verify
--  assignment authority per requested organization, self-profile updates had
--  no server-side column boundary, interface registration used bare joins
--  instead of asserting exactly one match per stable code.
--  (2nd pass) fn_assign_access silently skipped invalid ids instead of
--  rejecting the whole request; role-permission-change sync ran as two
--  separate round trips instead of one transaction; custom-role creation
--  wasn't atomic (role/grants/assignment could partially fail); global
--  security-configuration tables (roles, privileges, applications, modules,
--  interfaces, Application Grants) were gated only by holding the matching
--  interface privilege, not by confirmed Administrator authority; app_user
--  visibility didn't account for a user belonging to an organization only
--  through a secondary user_role membership; existing Administrator holders
--  weren't backfilled with the new child interfaces' per-interface rows.
--
-- IMPORTANT -- this file has NOT been executed against the live project (no
-- service-role key, DB password, or Supabase CLI session is available to the
-- assistant that wrote it). Read it before applying, apply it only in the
-- confirmed admin environment, and immediately verify: Administrator
-- can still sign in, still sees Access Control and every other admin screen,
-- and existing list pages still load. The rollback file fully reverts every
-- statement below if anything looks wrong.

begin;

-- ============================================================================
-- PART 1 -- Register the Access Control child interfaces. Every stable code
-- this depends on is resolved via `select ... into strict`, which itself
-- raises (aborting the whole transaction) if zero or more than one row
-- matches -- "assert exactly one, abort on missing/ambiguous", no extra
-- bookkeeping needed.
--
-- IMPERSONATION's parent_interface_id: confirmed via a direct read-only query
-- this session (before any draft of this migration existed) to be `null`.
-- The rollback restores it to `null` on that basis, not a guess.
--
-- Backfill: because user_role is per-interface, granting ADMIN the new
-- interfaces via role_interface_privilege alone does NOT retroactively reach
-- users who already hold an active Administrator assignment (their user_role
-- rows were cached at assignment time). Every (user, organization) pair with
-- an existing active Administrator user_role row gets the missing
-- per-interface rows for the 5 new child interfaces, resolving
-- application_id/module_id dynamically and skipping anything that already
-- exists. Never touches any other role's assignments.
-- ============================================================================
do $$
declare
  v_app_id bigint;
  v_module_id bigint;
  v_parent_interface_id bigint;
  v_admin_role_id bigint;
  v_full_access_privilege_id bigint;
  v_backfill_count int;
begin
  select application_id into strict v_app_id
    from admin.application where application_code = 'ROOT';
  select module_id into strict v_module_id
    from admin.application_module where module_code = 'ADMIN' and application_id = v_app_id;
  select interface_id into strict v_parent_interface_id
    from admin.application_interface where interface_code = 'ACCESS_CONTROL';
  select role_id into strict v_admin_role_id
    from admin.role where role_code = 'ADMIN';
  select privilege_id into strict v_full_access_privilege_id
    from admin.privilege where privilege_code = 'FULL_ACCESS';

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status)
  select v_app_id, v_module_id, v_parent_interface_id, v.code, v.name, v.description, true
  from (values
    ('ACCESS_ASSIGNMENTS', 'Assign Access', 'Guided bulk workflow: assign one role to one or more app users across one or more organizations.'),
    ('ACCESS_ROLE_PERMISSIONS', 'Role Permissions', 'Configure what a role grants -- affects every user currently assigned that role, in every organization.'),
    ('ACCESS_USER_ASSIGNMENTS', 'User Assignments', 'Per-user view of organization/role assignments, with Scan Access diagnostics and deep links to Role Permissions and Preview Access.'),
    ('ACCESS_EFFECTIVE_ACCESS', 'Preview Access', 'Read-only, persisted User -> Organization -> Roles -> Applications -> Modules -> Interfaces -> Actions view.'),
    ('ACCESS_DATA_ACCESS', 'Data Access', 'Read-only status page for per-table RLS/enforcement state. Never claims Active/Enforced without a verified policy.')
  ) as v(code, name, description)
  where not exists (
    select 1 from admin.application_interface ai where ai.interface_code = v.code
  );

  update admin.application_interface
  set parent_interface_id = v_parent_interface_id
  where interface_code = 'IMPERSONATION'
    and parent_interface_id is distinct from v_parent_interface_id;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_admin_role_id, ai.interface_id, v_full_access_privilege_id, 'ALLOW', true
  from admin.application_interface ai
  where ai.interface_code in ('ACCESS_ASSIGNMENTS', 'ACCESS_ROLE_PERMISSIONS', 'ACCESS_USER_ASSIGNMENTS', 'ACCESS_EFFECTIVE_ACCESS', 'ACCESS_DATA_ACCESS')
    and not exists (
      select 1 from admin.role_interface_privilege rip
      where rip.role_id = v_admin_role_id and rip.interface_id = ai.interface_id and rip.privilege_id = v_full_access_privilege_id
    );

  -- Administrator backfill: one user_role row per existing active (user, organization)
  -- Administrator assignment, per new child interface, skipping anything already present.
  insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select distinct ur.user_id, v_admin_role_id, ur.organization_id, v_app_id, v_module_id, ai.interface_id, true
  from admin.user_role ur
  cross join admin.application_interface ai
  where ur.role_id = v_admin_role_id
    and ur.status = true
    and ai.interface_code in ('ACCESS_ASSIGNMENTS', 'ACCESS_ROLE_PERMISSIONS', 'ACCESS_USER_ASSIGNMENTS', 'ACCESS_EFFECTIVE_ACCESS', 'ACCESS_DATA_ACCESS')
    and not exists (
      select 1 from admin.user_role ur2
      where ur2.user_id = ur.user_id and ur2.organization_id = ur.organization_id
        and ur2.role_id = v_admin_role_id and ur2.interface_id = ai.interface_id
    );
  get diagnostics v_backfill_count = row_count;

  raise notice 'Access Control child interfaces resolved: application_id=%, module_id=%, parent_interface_id=%, admin role_id=%, full_access privilege_id=%. Administrator backfill inserted % user_role row(s).',
    v_app_id, v_module_id, v_parent_interface_id, v_admin_role_id, v_full_access_privilege_id, v_backfill_count;
end $$;

-- ============================================================================
-- PART 2 -- Confirmed-Administrator helper. Global security configuration
-- (roles, privileges, applications, modules, interfaces, Application Grants)
-- must require holding the ADMIN role itself, not merely holding a matching
-- interface privilege -- a misconfigured organization-scoped custom role that
-- was independently granted, say, ROLES:UPDATE must NOT be able to modify
-- global configuration. Applied alongside (never instead of) the existing
-- per-interface privilege check on those tables' write policies below.
-- ============================================================================
create or replace function admin.fn_is_confirmed_administrator()
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (
    select 1
    from admin.app_user au
    join admin.user_role ur on ur.user_id = au.user_id and ur.status = true
    join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN' and r.status = true
    where au.auth_user_id = auth.uid() and au.status = true
  );
$$;

revoke all on function admin.fn_is_confirmed_administrator() from public;
grant execute on function admin.fn_is_confirmed_administrator() to authenticated;

-- ============================================================================
-- PART 3 -- Transactional bulk access assignment. All-or-nothing: every
-- requested user and organization is validated BEFORE any write; if any one
-- is invalid, inactive, or the caller lacks assignment authority in that
-- specific organization, the ENTIRE request is rejected and nothing is
-- written (never a partial apply with a silently-skipped id). Invalid ids
-- are reported via the exception's DETAIL. Skips exact duplicates for the
-- valid, authorized request. One function call = one transaction.
-- ============================================================================
create or replace function admin.fn_assign_access(
  p_user_ids bigint[],
  p_organization_ids bigint[],
  p_role_id bigint
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_interface_ids bigint[];
  v_created_total int := 0;
  v_row_count int;
  v_user_id bigint;
  v_org_id bigint;
  v_invalid_user_ids bigint[];
  v_invalid_org_ids bigint[];
  v_total_candidates int;
begin
  if p_user_ids is null or array_length(p_user_ids, 1) is null then
    raise exception 'At least one app user is required.';
  end if;
  if p_organization_ids is null or array_length(p_organization_ids, 1) is null then
    raise exception 'At least one organization is required.';
  end if;
  if p_role_id is null then
    raise exception 'A role is required.';
  end if;

  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not exists (select 1 from admin.role where role_id = p_role_id and status = true) then
    raise exception 'Role % is unknown or inactive.', p_role_id;
  end if;

  -- All-or-nothing validation: reject the complete request, writing nothing, if any supplied
  -- user or organization is invalid/inactive. Every invalid id is reported, not just the first.
  select array_agg(o) into v_invalid_org_ids
  from unnest(p_organization_ids) as o
  where not exists (select 1 from admin.organization where organization_id = o and status = true);

  select array_agg(u) into v_invalid_user_ids
  from unnest(p_user_ids) as u
  where not exists (select 1 from admin.app_user where user_id = u and status = true);

  if v_invalid_org_ids is not null or v_invalid_user_ids is not null then
    raise exception 'One or more requested users or organizations are invalid or inactive.'
      using detail = jsonb_build_object(
        'rejected_user_ids', coalesce(v_invalid_user_ids, array[]::bigint[]),
        'rejected_organization_ids', coalesce(v_invalid_org_ids, array[]::bigint[])
      )::text;
  end if;

  -- Organization-scoped authority: the caller must hold assignment privilege in EVERY requested
  -- organization -- authority in organization A never lets this touch organization B. Any one
  -- unauthorized organization rejects the complete request.
  foreach v_org_id in array p_organization_ids loop
    if not exists (
      select 1
      from admin.user_role ur
      join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
      join admin.application_interface ai on ai.interface_id = fp.interface_id
      where ur.user_id = v_caller_id and ur.organization_id = v_org_id and ur.status = true
        and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
    ) then
      raise exception 'You do not have permission to assign access in organization %.', v_org_id
        using detail = jsonb_build_object('unauthorized_organization_id', v_org_id)::text;
    end if;
  end loop;

  select array_agg(distinct interface_id) into v_interface_ids
  from admin.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';
  if v_interface_ids is null or array_length(v_interface_ids, 1) is null then
    raise exception 'This role has no active interface grants to assign.';
  end if;

  foreach v_user_id in array p_user_ids loop
    foreach v_org_id in array p_organization_ids loop
      insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
      select v_user_id, p_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
      from admin.application_interface ai
      where ai.interface_id = any(v_interface_ids)
        and ai.status = true
        and not exists (
          select 1 from admin.user_role ur2
          where ur2.user_id = v_user_id and ur2.organization_id = v_org_id
            and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id
        );
      get diagnostics v_row_count = row_count;
      v_created_total := v_created_total + v_row_count;
    end loop;
  end loop;

  select count(*) into v_total_candidates
  from admin.application_interface ai
  where ai.interface_id = any(v_interface_ids) and ai.status = true;
  v_total_candidates := v_total_candidates * array_length(p_user_ids, 1) * array_length(p_organization_ids, 1);

  return jsonb_build_object(
    'role_id', p_role_id,
    'users_processed', array_length(p_user_ids, 1),
    'organizations_processed', array_length(p_organization_ids, 1),
    'rows_created', v_created_total,
    'rows_skipped_existing', greatest(v_total_candidates - v_created_total, 0)
  );
end;
$$;

revoke all on function admin.fn_assign_access(bigint[], bigint[], bigint) from public;
grant execute on function admin.fn_assign_access(bigint[], bigint[], bigint) to authenticated;

-- ============================================================================
-- PART 4 -- Role-permission-change sync (holder cache repair only -- does not
-- touch role_interface_privilege itself). Adds user_role rows for interfaces
-- newly granted; removes rows for interfaces no longer granted. Called
-- internally by fn_save_role_grants (PART 5) as part of one atomic save, so
-- its own authority check is intentionally the plain per-interface privilege
-- check (the confirmed-Administrator gate is enforced once, by the caller).
-- ============================================================================
create or replace function admin.fn_sync_role_holders(p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_interface_ids bigint[];
  v_added int := 0;
  v_removed int := 0;
  v_row_count int;
  v_users_affected int;
  v_orgs_affected int;
  v_holder record;
begin
  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(v_caller_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where ur.user_id = v_caller_id and ur.status = true
      and ai.interface_code in ('ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS')
      and pr.privilege_code = 'UPDATE'
  ) then
    raise exception 'You do not have permission to synchronize this role''s holders.';
  end if;

  select count(distinct user_id), count(distinct organization_id) into v_users_affected, v_orgs_affected
  from admin.user_role where role_id = p_role_id;

  select array_agg(distinct interface_id) into v_interface_ids
  from admin.role_interface_privilege
  where role_id = p_role_id and status = true and effect = 'ALLOW';

  for v_holder in
    select distinct user_id, organization_id from admin.user_role where role_id = p_role_id
  loop
    insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
    select v_holder.user_id, p_role_id, v_holder.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
    from admin.application_interface ai
    where ai.interface_id = any(coalesce(v_interface_ids, array[]::bigint[]))
      and ai.status = true
      and not exists (
        select 1 from admin.user_role ur2
        where ur2.user_id = v_holder.user_id and ur2.organization_id = v_holder.organization_id
          and ur2.role_id = p_role_id and ur2.interface_id = ai.interface_id
      );
    get diagnostics v_row_count = row_count;
    v_added := v_added + v_row_count;
  end loop;

  delete from admin.user_role
  where role_id = p_role_id
    and interface_id <> all(coalesce(v_interface_ids, array[]::bigint[]));
  get diagnostics v_row_count = row_count;
  v_removed := v_row_count;

  return jsonb_build_object(
    'role_id', p_role_id,
    'rows_added', v_added,
    'rows_removed', v_removed,
    'users_affected', coalesce(v_users_affected, 0),
    'organizations_affected', coalesce(v_orgs_affected, 0)
  );
end;
$$;

revoke all on function admin.fn_sync_role_holders(bigint) from public;
grant execute on function admin.fn_sync_role_holders(bigint) to authenticated;

-- ============================================================================
-- PART 5 -- Save a role's Application Grants AND synchronize every existing
-- holder's cached user_role rows in ONE transaction (replaces the earlier
-- two-round-trip frontend sequence of a direct role_interface_privilege
-- write followed by a separate fn_sync_role_holders call). Requires BOTH the
-- ROLE_INTERFACES/ACCESS_ROLE_PERMISSIONS UPDATE privilege AND confirmed
-- Administrator authority -- Application Grants are global security
-- configuration.
-- ============================================================================
create or replace function admin.fn_save_role_grants(
  p_role_id bigint,
  p_insert jsonb,
  p_delete_ids bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_added int := 0;
  v_removed int := 0;
  v_sync jsonb;
begin
  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not (
    admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'UPDATE')
    and admin.fn_is_confirmed_administrator()
  ) then
    raise exception 'You do not have permission to change this role''s Application Grants.';
  end if;

  if p_delete_ids is not null and array_length(p_delete_ids, 1) is not null then
    delete from admin.role_interface_privilege
    where role_interface_privilege_id = any(p_delete_ids) and role_id = p_role_id;
    get diagnostics v_removed = row_count;
  end if;

  if p_insert is not null and jsonb_typeof(p_insert) = 'array' and jsonb_array_length(p_insert) > 0 then
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
    select p_role_id, (elem->>'interface_id')::bigint, (elem->>'privilege_id')::bigint, 'ALLOW', true
    from jsonb_array_elements(p_insert) as elem;
    get diagnostics v_added = row_count;
  end if;

  -- Same transaction: the holder-sync below sees the grant changes just made above.
  v_sync := admin.fn_sync_role_holders(p_role_id);

  return v_sync || jsonb_build_object('grants_added', v_added, 'grants_removed', v_removed);
end;
$$;

revoke all on function admin.fn_save_role_grants(bigint, jsonb, bigint[]) from public;
grant execute on function admin.fn_save_role_grants(bigint, jsonb, bigint[]) to authenticated;

-- ============================================================================
-- PART 6 -- Atomic custom-role creation: creating the role, creating its
-- Application Grants, and assigning it to the selected users/organizations
-- (by delegating to fn_assign_access, PART 3, so the same all-or-nothing
-- user/organization validation and per-organization authority check applies)
-- all happen in one transaction. Any failure -- including an invalid user or
-- organization in the assignment step -- rolls back the role and its grants
-- too, so a rejected request never leaves an empty role or partial grants
-- behind. Requires ROLES CREATE + ROLE_INTERFACES/ACCESS_ROLE_PERMISSIONS
-- CREATE + confirmed Administrator authority.
-- ============================================================================
create or replace function admin.fn_create_role_and_assign(
  p_role_code text,
  p_role_name text,
  p_role_description text,
  p_grants jsonb,
  p_user_ids bigint[],
  p_organization_ids bigint[]
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_caller_id bigint;
  v_new_role_id bigint;
  v_grants_added int := 0;
  v_assign_result jsonb;
  v_normalized_code text;
begin
  if p_role_code is null or length(btrim(p_role_code)) = 0 then
    raise exception 'A role code is required.';
  end if;
  if p_role_name is null or length(btrim(p_role_name)) = 0 then
    raise exception 'A role name is required.';
  end if;
  if p_grants is null or jsonb_typeof(p_grants) <> 'array' or jsonb_array_length(p_grants) = 0 then
    raise exception 'At least one interface grant is required to create a role.';
  end if;

  select user_id into v_caller_id from admin.app_user where auth_user_id = auth.uid() and status = true;
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if not (
    admin.fn_has_any_interface_privilege(array['ROLES'], 'CREATE')
    and admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'CREATE')
    and admin.fn_is_confirmed_administrator()
  ) then
    raise exception 'You do not have permission to create a role and its Application Grants.';
  end if;

  v_normalized_code := upper(btrim(p_role_code));
  if exists (select 1 from admin.role where role_code = v_normalized_code) then
    raise exception 'A role with code % already exists.', v_normalized_code;
  end if;

  insert into admin.role (role_code, role_name, role_description, status)
  values (v_normalized_code, btrim(p_role_name), p_role_description, true)
  returning role_id into v_new_role_id;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_new_role_id, (elem->>'interface_id')::bigint, (elem->>'privilege_id')::bigint, 'ALLOW', true
  from jsonb_array_elements(p_grants) as elem;
  get diagnostics v_grants_added = row_count;

  if v_grants_added = 0 then
    raise exception 'Failed to create any Application Grants for the new role.';
  end if;

  if p_user_ids is not null and array_length(p_user_ids, 1) is not null
     and p_organization_ids is not null and array_length(p_organization_ids, 1) is not null then
    -- Reuses fn_assign_access's own all-or-nothing validation and per-organization authority
    -- check -- if the assignment step fails for any reason, this whole function raises too,
    -- rolling back the role and grant inserts above along with it.
    v_assign_result := admin.fn_assign_access(p_user_ids, p_organization_ids, v_new_role_id);
  else
    v_assign_result := jsonb_build_object('users_processed', 0, 'organizations_processed', 0, 'rows_created', 0, 'rows_skipped_existing', 0);
  end if;

  return jsonb_build_object('role_id', v_new_role_id, 'grants_added', v_grants_added) || v_assign_result;
end;
$$;

revoke all on function admin.fn_create_role_and_assign(text, text, text, jsonb, bigint[], bigint[]) from public;
grant execute on function admin.fn_create_role_and_assign(text, text, text, jsonb, bigint[], bigint[]) to authenticated;

-- ============================================================================
-- PART 7 -- Self-profile update. The ONLY sanctioned way for a signed-in user
-- to change their own app_user row -- updates exactly these 5 columns for
-- auth_user_id = auth.uid(), nothing else (never status, organization_id,
-- auth_user_id, or email). The corresponding RLS UPDATE policy below removes
-- the old self-row bypass entirely so a raw client-side
-- supabase.from('app_user').update(...) can no longer touch any column of
-- your own row -- only this function can.
-- ============================================================================
create or replace function admin.fn_update_own_profile(
  p_first_name text,
  p_last_name text,
  p_display_name text,
  p_profile_image_path text,
  p_profile_image_updated_at timestamptz
)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
begin
  if p_display_name is null or length(btrim(p_display_name)) = 0 then
    raise exception 'Display name is required.';
  end if;

  update admin.app_user
  set first_name = p_first_name,
      last_name = p_last_name,
      display_name = p_display_name,
      profile_image_path = p_profile_image_path,
      profile_image_updated_at = p_profile_image_updated_at,
      updated_at = now()
  where auth_user_id = auth.uid();

  if not found then
    raise exception 'No active app user found for the current session.';
  end if;
end;
$$;

revoke all on function admin.fn_update_own_profile(text, text, text, text, timestamptz) from public;
grant execute on function admin.fn_update_own_profile(text, text, text, text, timestamptz) to authenticated;

-- ============================================================================
-- PART 8 -- Close two impersonation guard gaps: the target's own app_user.
-- status was never checked (only their user_role.status in that org), and
-- nothing prevented a second session while one was already open. Same
-- signature as before -- CREATE OR REPLACE, no frontend change required.
-- ============================================================================
create or replace function admin.fn_start_impersonation_session(
  p_target_user_id bigint,
  p_organization_id bigint,
  p_reason text
)
returns uuid
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_initiator_id bigint;
  v_has_impersonation_grant boolean;
  v_target_active boolean;
  v_target_in_org boolean;
  v_has_open_session boolean;
  v_scope jsonb;
  v_session_id uuid;
begin
  if p_target_user_id is null or p_organization_id is null then
    raise exception 'Target user and organization are required.';
  end if;

  if p_reason is null or length(btrim(p_reason)) = 0 then
    raise exception 'A reason is required to start an impersonation session.';
  end if;

  select user_id into v_initiator_id
  from admin.app_user
  where auth_user_id = auth.uid() and status = true;

  if v_initiator_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  if v_initiator_id = p_target_user_id then
    raise exception 'You cannot impersonate yourself.';
  end if;

  select exists (
    select 1 from app_audit.impersonation_audit
    where initiator_user_id = v_initiator_id and end_time is null
  ) into v_has_open_session;

  if v_has_open_session then
    raise exception 'You already have an active impersonation session. Exit it before starting another.';
  end if;

  select exists (
    select 1
    from admin.fn_effective_interface_privileges(v_initiator_id, p_organization_id) fp
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ai.interface_code = 'IMPERSONATION'
  ) into v_has_impersonation_grant;

  if not v_has_impersonation_grant then
    raise exception 'You do not have permission to impersonate users in this organization.';
  end if;

  select status into v_target_active from admin.app_user where user_id = p_target_user_id;

  if v_target_active is null or v_target_active = false then
    raise exception 'Target user is inactive and cannot be impersonated.';
  end if;

  select exists (
    select 1 from admin.user_role ur
    where ur.user_id = p_target_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ) into v_target_in_org;

  if not v_target_in_org then
    raise exception 'Target user does not belong to the specified organization.';
  end if;

  v_scope := admin.fn_impersonation_scope(v_initiator_id, p_target_user_id, p_organization_id);
  v_session_id := gen_random_uuid();

  insert into app_audit.impersonation_audit
    (session_id, initiator_user_id, target_user_id, organization_id, reason, effective_scope, start_time, outcome)
  values
    (v_session_id, v_initiator_id, p_target_user_id, p_organization_id, p_reason, v_scope, now(), 'STARTED');

  return v_session_id;
end;
$$;

revoke all on function admin.fn_start_impersonation_session(bigint, bigint, text) from public;
grant execute on function admin.fn_start_impersonation_session(bigint, bigint, text) to authenticated;

-- ============================================================================
-- PART 9 -- Row Level Security across every table that had none (confirmed
-- via review: only impersonation_audit + storage.objects had any policy
-- before this migration).
--
-- fn_has_any_interface_privilege: caller holds the privilege in ANY of their
-- own organization memberships combined -- used for organization-scoped
-- interfaces (USER_ROLES, APP_USERS, etc.) since role_interface_privilege
-- itself carries no organization_id (grants are global; user_role is where
-- organization scoping actually lives). fn_is_active_app_user: any
-- authenticated caller with an active app_user row -- used for read-broad
-- reference/config tables. fn_is_confirmed_administrator (PART 2): the
-- caller literally holds the ADMIN role -- required, in addition to the
-- matching privilege, for writes to global security configuration (roles,
-- privileges, applications, modules, interfaces, Application Grants), so an
-- organization-scoped custom role independently granted one of those
-- privileges still cannot modify global configuration.
--
-- app_user / user_role visibility: a caller can always read their own row.
-- Beyond that, fn_can_view_app_user checks whether the caller holds the
-- relevant privilege in ANY organization where the TARGET actually has
-- presence -- either the target's app_user.organization_id (their primary
-- org) OR any organization where the target holds an active user_role row.
-- This matters concretely: this session's own data has a user whose primary
-- organization differs from a second organization they also hold a role in
-- via user_role -- checking only the primary-org column would incorrectly
-- hide that user from an administrator whose privilege is scoped to the
-- *second* organization. Checking both preserves organization isolation
-- (the caller must still hold real privilege in a real, shared organization)
-- while letting confirmed Access Control administrators find every user
-- legitimately reachable from their own authorized organizations.
--
-- Every policy requires `to authenticated` plus a resolvable app_user row, so
-- unauthenticated/anon requests are denied everywhere below. Write policies
-- on app_user/user_role (INSERT/UPDATE/DELETE) remain gated by
-- fn_has_any_interface_privilege rather than a single organization, because
-- the RPCs above (fn_assign_access, fn_save_role_grants,
-- fn_create_role_and_assign) are where organization- and role-scoped write
-- authority is actually enforced for the flows built so far; direct-table
-- writes from other existing call sites (e.g. addMembership/removeMembership)
-- are a documented follow-up to route through those RPCs too.
-- ============================================================================
create or replace function admin.fn_has_any_interface_privilege(
  p_interface_codes text[],
  p_privilege_code text default 'READ'
)
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (
    select 1
    from admin.app_user au
    join admin.user_role ur on ur.user_id = au.user_id and ur.status = true
    join admin.fn_effective_interface_privileges(au.user_id, ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid()
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code
  );
$$;

revoke all on function admin.fn_has_any_interface_privilege(text[], text) from public;
grant execute on function admin.fn_has_any_interface_privilege(text[], text) to authenticated;

create or replace function admin.fn_is_active_app_user()
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (select 1 from admin.app_user where auth_user_id = auth.uid() and status = true);
$$;

revoke all on function admin.fn_is_active_app_user() from public;
grant execute on function admin.fn_is_active_app_user() to authenticated;

create or replace function admin.fn_caller_user_id()
returns bigint
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select user_id from admin.app_user where auth_user_id = auth.uid();
$$;

revoke all on function admin.fn_caller_user_id() from public;
grant execute on function admin.fn_caller_user_id() to authenticated;

create or replace function admin.fn_has_interface_privilege_in_org(
  p_organization_id bigint,
  p_interface_codes text[],
  p_privilege_code text default 'READ'
)
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select exists (
    select 1
    from admin.app_user au
    join admin.fn_effective_interface_privileges(au.user_id, p_organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where au.auth_user_id = auth.uid()
      and ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code
  );
$$;

revoke all on function admin.fn_has_interface_privilege_in_org(bigint, text[], text) from public;
grant execute on function admin.fn_has_interface_privilege_in_org(bigint, text[], text) to authenticated;

create or replace function admin.fn_can_view_app_user(
  p_target_user_id bigint,
  p_target_primary_organization_id bigint,
  p_interface_codes text[]
)
returns boolean
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select
    admin.fn_has_interface_privilege_in_org(p_target_primary_organization_id, p_interface_codes, 'READ')
    or exists (
      select 1 from admin.user_role ur
      where ur.user_id = p_target_user_id and ur.status = true
        and admin.fn_has_interface_privilege_in_org(ur.organization_id, p_interface_codes, 'READ')
    );
$$;

revoke all on function admin.fn_can_view_app_user(bigint, bigint, text[]) from public;
grant execute on function admin.fn_can_view_app_user(bigint, bigint, text[]) to authenticated;

-- -- app_user --------------------------------------------------------------
alter table admin.app_user enable row level security;
drop policy if exists app_user_select on admin.app_user;
create policy app_user_select on admin.app_user for select to authenticated
  using (
    auth_user_id = auth.uid()
    or admin.fn_can_view_app_user(user_id, organization_id, array['APP_USERS', 'USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'])
  );
drop policy if exists app_user_insert on admin.app_user;
create policy app_user_insert on admin.app_user for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE'));
drop policy if exists app_user_update on admin.app_user;
create policy app_user_update on admin.app_user for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'UPDATE'));
drop policy if exists app_user_delete on admin.app_user;
create policy app_user_delete on admin.app_user for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['APP_USERS'], 'DELETE'));

-- -- user_role ------------------------------------------------------------------
alter table admin.user_role enable row level security;
drop policy if exists user_role_select on admin.user_role;
create policy user_role_select on admin.user_role for select to authenticated
  using (
    user_id = admin.fn_caller_user_id()
    or admin.fn_has_interface_privilege_in_org(organization_id, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS', 'ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS', 'IMPERSONATION'])
  );
drop policy if exists user_role_insert on admin.user_role;
create policy user_role_insert on admin.user_role for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'CREATE'));
drop policy if exists user_role_update on admin.user_role;
create policy user_role_update on admin.user_role for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'UPDATE'));
drop policy if exists user_role_delete on admin.user_role;
create policy user_role_delete on admin.user_role for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'], 'DELETE'));

-- -- organization -----------------------------------------------------------
alter table admin.organization enable row level security;
drop policy if exists organization_select on admin.organization;
create policy organization_select on admin.organization for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists organization_insert on admin.organization;
create policy organization_insert on admin.organization for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['ORGANIZATIONS'], 'CREATE'));
drop policy if exists organization_update on admin.organization;
create policy organization_update on admin.organization for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['ORGANIZATIONS'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['ORGANIZATIONS'], 'UPDATE'));
drop policy if exists organization_delete on admin.organization;
create policy organization_delete on admin.organization for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['ORGANIZATIONS'], 'DELETE'));

-- -- application -------------------------------------------------------------- (global config)
alter table admin.application enable row level security;
drop policy if exists application_select on admin.application;
create policy application_select on admin.application for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists application_insert on admin.application;
create policy application_insert on admin.application for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['APPLICATIONS'], 'CREATE') and admin.fn_is_confirmed_administrator());
drop policy if exists application_update on admin.application;
create policy application_update on admin.application for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['APPLICATIONS'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['APPLICATIONS'], 'UPDATE') and admin.fn_is_confirmed_administrator());
drop policy if exists application_delete on admin.application;
create policy application_delete on admin.application for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['APPLICATIONS'], 'DELETE') and admin.fn_is_confirmed_administrator());

-- -- application_module -------------------------------------------------------- (global config)
alter table admin.application_module enable row level security;
drop policy if exists application_module_select on admin.application_module;
create policy application_module_select on admin.application_module for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists application_module_insert on admin.application_module;
create policy application_module_insert on admin.application_module for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['APPLICATION_MODULES'], 'CREATE') and admin.fn_is_confirmed_administrator());
drop policy if exists application_module_update on admin.application_module;
create policy application_module_update on admin.application_module for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['APPLICATION_MODULES'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['APPLICATION_MODULES'], 'UPDATE') and admin.fn_is_confirmed_administrator());
drop policy if exists application_module_delete on admin.application_module;
create policy application_module_delete on admin.application_module for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['APPLICATION_MODULES'], 'DELETE') and admin.fn_is_confirmed_administrator());

-- -- application_interface ------------------------------------------------------ (global config)
alter table admin.application_interface enable row level security;
drop policy if exists application_interface_select on admin.application_interface;
create policy application_interface_select on admin.application_interface for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists application_interface_insert on admin.application_interface;
create policy application_interface_insert on admin.application_interface for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['APPLICATION_INTERFACES'], 'CREATE') and admin.fn_is_confirmed_administrator());
drop policy if exists application_interface_update on admin.application_interface;
create policy application_interface_update on admin.application_interface for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['APPLICATION_INTERFACES'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['APPLICATION_INTERFACES'], 'UPDATE') and admin.fn_is_confirmed_administrator());
drop policy if exists application_interface_delete on admin.application_interface;
create policy application_interface_delete on admin.application_interface for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['APPLICATION_INTERFACES'], 'DELETE') and admin.fn_is_confirmed_administrator());

-- -- role ---------------------------------------------------------------------- (global config)
alter table admin.role enable row level security;
drop policy if exists role_select on admin.role;
create policy role_select on admin.role for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists role_insert on admin.role;
create policy role_insert on admin.role for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['ROLES'], 'CREATE') and admin.fn_is_confirmed_administrator());
drop policy if exists role_update on admin.role;
create policy role_update on admin.role for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['ROLES'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['ROLES'], 'UPDATE') and admin.fn_is_confirmed_administrator());
drop policy if exists role_delete on admin.role;
create policy role_delete on admin.role for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['ROLES'], 'DELETE') and admin.fn_is_confirmed_administrator());

-- -- privilege ------------------------------------------------------------------ (global config)
alter table admin.privilege enable row level security;
drop policy if exists privilege_select on admin.privilege;
create policy privilege_select on admin.privilege for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists privilege_insert on admin.privilege;
create policy privilege_insert on admin.privilege for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['PRIVILEGES'], 'CREATE') and admin.fn_is_confirmed_administrator());
drop policy if exists privilege_update on admin.privilege;
create policy privilege_update on admin.privilege for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['PRIVILEGES'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['PRIVILEGES'], 'UPDATE') and admin.fn_is_confirmed_administrator());
drop policy if exists privilege_delete on admin.privilege;
create policy privilege_delete on admin.privilege for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['PRIVILEGES'], 'DELETE') and admin.fn_is_confirmed_administrator());

-- -- role_interface_privilege ("Application Grants") --------------------------- (global config)
alter table admin.role_interface_privilege enable row level security;
drop policy if exists role_interface_privilege_select on admin.role_interface_privilege;
create policy role_interface_privilege_select on admin.role_interface_privilege for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists role_interface_privilege_insert on admin.role_interface_privilege;
create policy role_interface_privilege_insert on admin.role_interface_privilege for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'CREATE') and admin.fn_is_confirmed_administrator());
drop policy if exists role_interface_privilege_update on admin.role_interface_privilege;
create policy role_interface_privilege_update on admin.role_interface_privilege for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'UPDATE') and admin.fn_is_confirmed_administrator())
  with check (admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'UPDATE') and admin.fn_is_confirmed_administrator());
drop policy if exists role_interface_privilege_delete on admin.role_interface_privilege;
create policy role_interface_privilege_delete on admin.role_interface_privilege for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['ROLE_INTERFACES', 'ACCESS_ROLE_PERMISSIONS'], 'DELETE') and admin.fn_is_confirmed_administrator());

-- -- country / state / city ------------------------------------------------------
alter table admin.country enable row level security;
drop policy if exists country_select on admin.country;
create policy country_select on admin.country for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists country_insert on admin.country;
create policy country_insert on admin.country for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'CREATE'));
drop policy if exists country_update on admin.country;
create policy country_update on admin.country for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'UPDATE'));
drop policy if exists country_delete on admin.country;
create policy country_delete on admin.country for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['COUNTRIES'], 'DELETE'));

alter table admin.state enable row level security;
drop policy if exists state_select on admin.state;
create policy state_select on admin.state for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists state_insert on admin.state;
create policy state_insert on admin.state for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['STATES'], 'CREATE'));
drop policy if exists state_update on admin.state;
create policy state_update on admin.state for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['STATES'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['STATES'], 'UPDATE'));
drop policy if exists state_delete on admin.state;
create policy state_delete on admin.state for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['STATES'], 'DELETE'));

alter table admin.city enable row level security;
drop policy if exists city_select on admin.city;
create policy city_select on admin.city for select to authenticated
  using (admin.fn_is_active_app_user());
drop policy if exists city_insert on admin.city;
create policy city_insert on admin.city for insert to authenticated
  with check (admin.fn_has_any_interface_privilege(array['CITIES'], 'CREATE'));
drop policy if exists city_update on admin.city;
create policy city_update on admin.city for update to authenticated
  using (admin.fn_has_any_interface_privilege(array['CITIES'], 'UPDATE'))
  with check (admin.fn_has_any_interface_privilege(array['CITIES'], 'UPDATE'));
drop policy if exists city_delete on admin.city;
create policy city_delete on admin.city for delete to authenticated
  using (admin.fn_has_any_interface_privilege(array['CITIES'], 'DELETE'));

-- ============================================================================
-- PART 10 -- Append-only audit table for the password-administration Edge
-- Function (supabase/functions/set-temporary-password). No insert/update/
-- delete policy: the function writes via a service-role client that bypasses
-- RLS entirely, same reasoning as impersonation_audit.
-- ============================================================================
create table if not exists app_audit.password_admin_audit (
  password_admin_audit_id bigint generated always as identity primary key,
  actor_user_id bigint not null references admin.app_user (user_id),
  target_user_id bigint not null references admin.app_user (user_id),
  action text not null,
  created_at timestamptz not null default now(),
  constraint password_admin_audit_action_check check (action in ('SET_TEMPORARY_PASSWORD'))
);

comment on table app_audit.password_admin_audit is
  'Append-only audit trail for administrator password actions performed via the set-temporary-password Edge Function. No direct client writes -- the function uses the service-role key server-side.';

create index if not exists idx_password_admin_audit_target on app_audit.password_admin_audit (target_user_id);
create index if not exists idx_password_admin_audit_actor on app_audit.password_admin_audit (actor_user_id);

alter table app_audit.password_admin_audit enable row level security;
drop policy if exists password_admin_audit_select on app_audit.password_admin_audit;
create policy password_admin_audit_select on app_audit.password_admin_audit for select to authenticated
  using (
    exists (
      select 1 from admin.app_user au
      where au.auth_user_id = auth.uid()
        and au.user_id in (password_admin_audit.actor_user_id, password_admin_audit.target_user_id)
    )
    or admin.fn_has_any_interface_privilege(array['APP_USERS'], 'READ')
  );

commit;

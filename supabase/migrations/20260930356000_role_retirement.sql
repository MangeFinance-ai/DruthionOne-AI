-- Druthion One -- controlled role retirement and hard deletion, replacing "rely on FK behavior"
-- with an explicit, atomic, audited RPC for both.
--
-- ⚠️ NOT APPLIED. Written, reviewed and tested locally only. Depends on 20260930355000
--    (admin.fn_is_platform_protected_role, admin.fn_can_manage_role's hardened global branch).
--
-- ============================================================================================
-- WHY AN RPC, NOT A CASCADE
-- ============================================================================================
-- admin.role has no ON DELETE CASCADE from role_interface_privilege / organization_role /
-- user_role today (confirmed live: those foreign keys have no cascade action), so a bare DELETE
-- on admin.role would simply fail with a foreign-key violation the moment any row anywhere
-- references it -- which is safe, but gives an administrator no path to actually retire a role
-- that IS in use, and no way to distinguish "in use, therefore deactivate" from "never used,
-- therefore safe to physically remove." This migration adds both paths explicitly, matching the
-- required business result: retiring a role stops it granting access everywhere, but never
-- touches an employee, an Auth identity, or audit history.
--
-- ============================================================================================
-- OBJECTS
-- ============================================================================================
--   admin.fn_is_platform_protected_role   already exists (20260930355000) -- the single retirement
--                                          gate this migration enforces, never re-derived here.
--   admin.fn_role_retirement_preview(role_id)   read-only: the confirmation screen's data.
--   admin.fn_can_hard_delete_role(role_id)      read-only: eligibility + the exact blocking reasons.
--   admin.fn_retire_role(role_id, confirmation) the atomic soft-retirement (status=false + cascade
--                                                deactivation), idempotent, protected-role-blocked.
--   admin.fn_hard_delete_role(role_id, confirmation)   physical DELETE, ONLY when
--                                                fn_can_hard_delete_role says it is safe.
--
-- AUTHORIZATION: admin.fn_can_manage_role(role_id, 'DELETE') for every one of the four -- the SAME
-- oracle role_delete's own RLS policy already uses, and (since 20260930355000) already requires
-- provider-root context for a global role and owning-organization ROLES/DELETE for an
-- organization-owned one. No new authorization concept.
--
-- Reversible: supabase/rollbacks/20260930356000_role_retirement_rollback.sql

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_is_platform_protected_role(bigint)') is null
     or to_regprocedure('admin.fn_can_manage_role(bigint,text)') is null then
    raise exception '20260930356000 requires 20260930355000 to have run first. Nothing was changed.';
  end if;
  if to_regclass('admin.access_change_audit') is null then
    raise exception '20260930356000 requires admin.access_change_audit. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_legacy_user_id_for(uuid)') is null then
    raise exception '20260930356000 requires admin.fn_legacy_user_id_for(uuid). Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================================
-- PART 1 -- fn_role_retirement_preview: the confirmation screen's data, exactly.
-- ============================================================================================
create or replace function admin.fn_role_retirement_preview(p_role_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_role admin.role%rowtype;
  v_org_name text;
  v_app_name text;
  v_is_protected boolean;
  v_orgs_enabled integer;
  v_employees_affected integer;
  v_active_grants integer;
  v_active_interface_grants integer;
begin
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % was not found.', p_role_id;
  end if;
  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to retire or inspect retirement for role %.', p_role_id using errcode = '42501';
  end if;

  select organization_name into v_org_name from admin.organization where organization_id = v_role.organization_id;
  select application_name into v_app_name from admin.application where application_id = v_role.application_id;
  v_is_protected := admin.fn_is_platform_protected_role(p_role_id);

  select count(*) into v_orgs_enabled from admin.organization_role where role_id = p_role_id and status = true;
  select count(distinct auth_user_id) into v_employees_affected from admin.user_role where role_id = p_role_id and status = true and auth_user_id is not null;
  select count(*) into v_active_grants from admin.user_role where role_id = p_role_id and status = true;
  select count(*) into v_active_interface_grants from admin.role_interface_privilege where role_id = p_role_id and status = true;

  return jsonb_build_object(
    'role_id', v_role.role_id,
    'role_code', v_role.role_code,
    'role_name', v_role.role_name,
    'scope', case when v_role.organization_id is null then 'global' else 'organization' end,
    'organization_id', v_role.organization_id,
    'organization_name', v_org_name,
    'application_id', v_role.application_id,
    'application_name', v_app_name,
    'is_active', v_role.status,
    'is_protected', v_is_protected,
    'organizations_enabled_count', v_orgs_enabled,
    'employees_affected_count', v_employees_affected,
    'active_user_role_rows_count', v_active_grants,
    'active_interface_grant_count', v_active_interface_grants,
    'can_hard_delete', (admin.fn_can_hard_delete_role(p_role_id) ->> 'eligible')::boolean,
    'hard_delete_blocking_reasons', (admin.fn_can_hard_delete_role(p_role_id) -> 'reasons')
  );
end;
$function$;

revoke all on function admin.fn_role_retirement_preview(bigint) from public, anon, service_role;
grant execute on function admin.fn_role_retirement_preview(bigint) to authenticated;

-- ============================================================================================
-- PART 2 -- fn_can_hard_delete_role: eligibility ONLY for "an unused, erroneous custom role."
-- ============================================================================================
create or replace function admin.fn_can_hard_delete_role(p_role_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_reasons text[] := array[]::text[];
  v_role admin.role%rowtype;
begin
  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    return jsonb_build_object('eligible', false, 'reasons', jsonb_build_array('Role does not exist.'));
  end if;

  if admin.fn_is_platform_protected_role(p_role_id) then
    v_reasons := v_reasons || 'Role is platform-protected.';
  end if;
  if exists (select 1 from admin.user_role where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has user assignments (active or historical).';
  end if;
  if exists (select 1 from admin.role_interface_privilege where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has interface grants.';
  end if;
  if exists (select 1 from admin.organization_role where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has organization enablements.';
  end if;
  if exists (select 1 from admin.role_application where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has application authorization links.';
  end if;
  if exists (select 1 from admin.application where default_admin_role_code = v_role.role_code) then
    v_reasons := v_reasons || 'Role code is an application''s default admin role.';
  end if;
  if exists (select 1 from admin.access_change_audit where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role has access-change audit history that must be preserved.';
  end if;
  if exists (select 1 from admin.user_creation_request where requested_role_id = p_role_id) then
    v_reasons := v_reasons || 'Role is referenced by a user-creation request.';
  end if;
  if exists (select 1 from admin.user_creation_request_assignment where role_id = p_role_id) then
    v_reasons := v_reasons || 'Role is referenced by a user-creation request assignment.';
  end if;
  if exists (select 1 from admin.role where parent_role_id = p_role_id) then
    v_reasons := v_reasons || 'Another role is contained under this one (parent_role_id).';
  end if;

  return jsonb_build_object('eligible', array_length(v_reasons, 1) is null, 'reasons', to_jsonb(v_reasons));
end;
$function$;

revoke all on function admin.fn_can_hard_delete_role(bigint) from public, anon, service_role;
grant execute on function admin.fn_can_hard_delete_role(bigint) to authenticated;

-- ============================================================================================
-- PART 3 -- fn_retire_role: the controlled, atomic, idempotent soft-retirement.
-- ============================================================================================
create or replace function admin.fn_retire_role(p_role_id bigint, p_confirmation text)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_rows_user_role integer := 0;
  v_rows_org_role integer := 0;
  v_rows_interface integer := 0;
  v_orgs_affected integer := 0;
  v_employees_affected integer := 0;
  v_audit_id bigint;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_confirmation is distinct from 'RETIRE' then
    raise exception 'Type RETIRE exactly to confirm this role retirement.';
  end if;

  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % was not found.', p_role_id;
  end if;

  -- ⚠️ SAME AUTHORITY AS role_delete's OWN RLS POLICY. For a global role this now requires
  --    provider-root context (20260930355000); for an organization-owned role, ROLES/DELETE in
  --    its OWNING organization -- never merely being a confirmed administrator switched into it.
  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to retire role %.', p_role_id using errcode = '42501';
  end if;

  -- ⚠️ PROTECTED ROLES CAN NEVER BE RETIRED, PERIOD -- not even by a confirmed System
  --    Administrator at provider root. This is the one check no authorization level bypasses.
  if admin.fn_is_platform_protected_role(p_role_id) then
    raise exception 'Role % is platform-protected and cannot be retired.', v_role.role_code using errcode = '42501';
  end if;

  -- ⚠️ IDEMPOTENT. Retiring an already-retired role is a no-op success, not an error -- a second
  --    click, or a retry after a dropped connection, must never raise or double-count.
  if v_role.status = false then
    return jsonb_build_object(
      'role_id', p_role_id, 'outcome', 'already_retired',
      'organizations_affected', 0, 'employees_affected', 0,
      'rows_deactivated_user_role', 0, 'rows_deactivated_organization_role', 0, 'rows_deactivated_interface_grants', 0
    );
  end if;

  select count(distinct organization_id) into v_orgs_affected from admin.user_role where role_id = p_role_id and status = true;
  select count(distinct auth_user_id) into v_employees_affected from admin.user_role where role_id = p_role_id and status = true and auth_user_id is not null;

  -- 1. Role inactive.
  update admin.role set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where role_id = p_role_id;

  -- 2. Retire every active user_role row this role granted, across every organization.
  update admin.user_role set status = false, deactivated_at = now()
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_user_role = row_count;

  -- 3. Deactivate organization_role enablements.
  update admin.organization_role set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_org_role = row_count;

  -- 4. Deactivate its interface grants.
  update admin.role_interface_privilege set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where role_id = p_role_id and status = true;
  get diagnostics v_rows_interface = row_count;

  -- 5. Prevent new assignments: automatic. fn_assign_access requires both r.status = true and
  --    (for anything but the literal global ADMIN) an active organization_role row -- both are
  --    now false for this role, everywhere.

  -- 6 & 7. Employees, memberships, Auth users and audit rows: never touched by this function.
  --    Write ONE audit record for the retirement itself.
  insert into admin.access_change_audit
    (action, actor_user_id, organization_id, role_id, rows_deactivated, created_at, actor_auth_user_id)
  values
    ('RETIRE_ROLE', admin.fn_legacy_user_id_for(v_caller_auth), v_role.organization_id, p_role_id,
     v_rows_user_role + v_rows_org_role + v_rows_interface, now(), v_caller_auth)
  returning access_change_audit_id into v_audit_id;

  return jsonb_build_object(
    'role_id', p_role_id,
    'outcome', 'retired',
    'audit_reference', v_audit_id,
    'organizations_affected', v_orgs_affected,
    'employees_affected', v_employees_affected,
    'rows_deactivated_user_role', v_rows_user_role,
    'rows_deactivated_organization_role', v_rows_org_role,
    'rows_deactivated_interface_grants', v_rows_interface
  );
end;
$function$;

comment on function admin.fn_retire_role(bigint, text) is
  '20260930356000: atomically deactivates a role and every active user_role / organization_role / role_interface_privilege row it granted, everywhere. Never touches wfo.wfo_employee, admin.app_user, auth.users, or existing audit rows. Idempotent -- retiring an already-retired role returns outcome=already_retired rather than raising. Protected roles are refused unconditionally. Authorization mirrors role_delete''s own RLS oracle exactly.';

revoke all on function admin.fn_retire_role(bigint, text) from public, anon, service_role;
grant execute on function admin.fn_retire_role(bigint, text) to authenticated;

-- ============================================================================================
-- PART 4 -- fn_hard_delete_role: physical DELETE, gated entirely by fn_can_hard_delete_role.
-- ============================================================================================
create or replace function admin.fn_hard_delete_role(p_role_id bigint, p_confirmation text)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_eligibility jsonb;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_confirmation is distinct from 'DELETE' then
    raise exception 'Type DELETE exactly to confirm this permanent role deletion.';
  end if;

  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % was not found.', p_role_id;
  end if;

  if not admin.fn_can_manage_role(p_role_id, 'DELETE') then
    raise exception 'You do not have permission to delete role %.', p_role_id using errcode = '42501';
  end if;

  v_eligibility := admin.fn_can_hard_delete_role(p_role_id);
  if not (v_eligibility ->> 'eligible')::boolean then
    raise exception 'Role % cannot be permanently deleted: %', v_role.role_code, (v_eligibility -> 'reasons')::text
      using errcode = '23503';
  end if;

  -- Defensive, explicit deletes in dependency order -- eligibility already proved these are
  -- empty; this is never relied on to silently remove rows eligibility did not account for.
  delete from admin.role_application where role_id = p_role_id;
  delete from admin.organization_role where role_id = p_role_id;
  delete from admin.role_interface_privilege where role_id = p_role_id;
  delete from admin.role where role_id = p_role_id;

  insert into admin.access_change_audit (action, actor_user_id, organization_id, role_id, created_at, actor_auth_user_id)
  values ('HARD_DELETE_ROLE', admin.fn_legacy_user_id_for(v_caller_auth), v_role.organization_id, null, now(), v_caller_auth);

  return jsonb_build_object('role_id', p_role_id, 'role_code', v_role.role_code, 'outcome', 'deleted');
end;
$function$;

comment on function admin.fn_hard_delete_role(bigint, text) is
  '20260930356000: physical DELETE, permitted ONLY when fn_can_hard_delete_role reports eligible=true (no assignments ever, no grants, no enablements, not a default-admin role, no audit or containment dependency). Writes one HARD_DELETE_ROLE audit row with role_id left null (the row it names no longer exists) but organization_id preserved.';

revoke all on function admin.fn_hard_delete_role(bigint, text) from public, anon, service_role;
grant execute on function admin.fn_hard_delete_role(bigint, text) to authenticated;

-- ============================================================================================
-- PART 5 -- postconditions
-- ============================================================================================
do $postcheck$
begin
  if to_regprocedure('admin.fn_role_retirement_preview(bigint)') is null
     or to_regprocedure('admin.fn_can_hard_delete_role(bigint)') is null
     or to_regprocedure('admin.fn_retire_role(bigint,text)') is null
     or to_regprocedure('admin.fn_hard_delete_role(bigint,text)') is null then
    raise exception 'Postcondition failed: not all four functions exist.';
  end if;
  if has_function_privilege('anon', 'admin.fn_retire_role(bigint,text)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_retire_role(bigint,text)', 'EXECUTE')
     or has_function_privilege('anon', 'admin.fn_hard_delete_role(bigint,text)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_hard_delete_role(bigint,text)', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute a retirement/deletion function.';
  end if;
  if (select prosrc from pg_proc where oid = to_regprocedure('admin.fn_retire_role(bigint,text)')) not like '%fn_is_platform_protected_role%' then
    raise exception 'Postcondition failed: fn_retire_role does not check protected-role status.';
  end if;
  raise notice 'Postconditions passed. Role retirement and hard-delete are now controlled RPCs.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';

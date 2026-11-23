-- Druthion One -- the missing write path for admin.organization_role: enabling (and disabling) a
-- role for an organization, discovered while preparing the manual RBAC pilot (EMPLOYEE,
-- HR_MANAGER, WFO_ADMIN, FINANCE_ADMIN, MFIN_ADMIN).
--
-- ⚠️ NOT APPLIED. Written and reviewed only, per the pilot-preparation task's explicit
--    instruction not to seed roles/permissions or deploy production changes in this pass.
--
-- ============================================================================================
-- WHY THIS EXISTS -- A PILOT-BLOCKING GAP, NOT A COSMETIC ONE
-- ============================================================================================
-- admin.fn_assign_access refuses to grant ANY role other than the literal global ADMIN unless
-- admin.organization_role already has an active (organization_id, role_id) row for the target
-- organization ("Role % is not enabled for organization %."). Confirmed live: admin.organization_role
-- carries a SELECT policy only (organization_role_select) -- no INSERT policy at all -- and every
-- INSERT into it in this codebase happens inside a SECURITY DEFINER function that runs it as ONE
-- STEP of a larger operation: admin.fn_create_role_and_assign (a brand-new organization-owned
-- role), admin.fn_complete_organization_onboarding / fn_complete_organization_setup (the ONE
-- "default_admin_role_code" per newly-provisioned application, e.g. WFO_ADMIN for WFO, MFIN_ADMIN
-- for MFIN -- confirmed against admin.application.default_admin_role_code and the live
-- organization_role rows: Kashi CO. has ORG_ADMIN/WFO_ADMIN/DTS_CORE_ADMIN enabled, nothing else).
--
-- There is NO path anywhere -- UI, RPC, or otherwise -- to enable an EXISTING role (most
-- importantly a GLOBAL one, which is exactly how this pilot's own instructions ask for EMPLOYEE,
-- HR_MANAGER, WFO_ADMIN, FINANCE_ADMIN and MFIN_ADMIN to be created) for an organization it was
-- not auto-enabled for at onboarding time. WFO_ADMIN happens to already be enabled for Kashi CO.
-- (it was that application's default admin role when WFO was provisioned there) -- but EMPLOYEE
-- and HR_MANAGER (new WFO roles, neither the WFO default) and FINANCE_ADMIN (a new MFIN role)
-- would have NO way to ever be enabled for the pilot's organization once created. Every
-- fn_assign_access call for them would fail with "Role % is not enabled for organization %.",
-- which is exactly the literal step this pilot's checklist names
-- ("Enabling the role for organizations where its application is provisioned") and exactly why it
-- was caught before the manual pilot began rather than partway through it.
--
-- ============================================================================================
-- THE FIX -- fills the SAME model, does not add a parallel one
-- ============================================================================================
-- Two RPCs, mirroring the existing enable-at-onboarding INSERT exactly (organization_id, role_id,
-- status) -- never a new table, never a new authorization concept:
--
--   admin.fn_enable_role_for_organization(p_organization_id, p_role_id) -- idempotent: reactivates
--     an existing inactive row rather than inserting a second one (this table, like admin.user_role,
--     has no uniqueness constraint of its own -- reactivate-first avoids adding to that class of
--     problem, not just avoiding it by accident).
--   admin.fn_disable_role_for_organization(p_organization_id, p_role_id) -- deactivates
--     (status = false), never deletes: assignment HISTORY under a disabled enablement is
--     untouched, matching "deactivate a role without deleting its history" everywhere else in
--     this schema. Existing active admin.user_role grants under the role are NOT touched by this
--     function -- disabling further assignment is not retroactive revocation, which is a separate,
--     already-existing operation (fn_remove_access) an administrator makes deliberately.
--
-- AUTHORIZATION: admin.fn_can_create_role(p_organization_id, r.application_id) -- the EXACT SAME
-- oracle admin.role's own role_insert/role_update RLS policies already use. Enabling a role for an
-- organization is the same authority as creating one there: a confirmed System Administrator may
-- always do it; an Organization Administrator needs ROLES/CREATE in that organization plus the
-- role's application provisioned there. No new authorization rule is introduced.
--
-- VALIDATION: the role's OWN application (role.application_id -- never re-derived, never a
-- parameter) must be effectively provisioned to the target organization
-- (admin.fn_effective_organization_application, the existing ancestor-aware oracle, reused rather
-- than re-derived) -- this is the literal "where its application is provisioned" the pilot's
-- checklist names. Global and organization-owned roles are both handled: a global role has no
-- organization scope restriction of its own to check beyond this.
--
-- ⚠️ NO NEW DEPENDENCY ON admin.app_user. created_by/updated_by are resolved through the EXISTING
--    admin.fn_legacy_user_id_for(auth.uid()) compatibility helper -- the same one
--    admin.fn_assign_access already calls for the same columns -- never a new read of app_user.
--
-- Reversible: supabase/rollbacks/20260930354000_organization_role_enablement_rollback.sql

begin;

do $preflight$
begin
  if to_regclass('admin.organization_role') is null then
    raise exception '20260930354000 requires admin.organization_role. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_create_role(bigint,bigint)') is null then
    raise exception '20260930354000 requires admin.fn_can_create_role(bigint,bigint). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null then
    raise exception '20260930354000 requires admin.fn_effective_organization_application(bigint,bigint). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_legacy_user_id_for(uuid)') is null then
    raise exception '20260930354000 requires admin.fn_legacy_user_id_for(uuid). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception '20260930354000 requires admin.fn_session_must_change_password(). Nothing was changed.';
  end if;
end $preflight$;

create or replace function admin.fn_enable_role_for_organization(p_organization_id bigint, p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_existing_id bigint;
  v_existing_status boolean;
  v_new_id bigint;
  v_outcome text;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if p_role_id is null then
    raise exception 'A role is required.';
  end if;

  select * into v_role from admin.role where role_id = p_role_id and status = true;
  if not found then
    raise exception 'Role % is unknown or inactive.', p_role_id;
  end if;

  if not exists (select 1 from admin.organization o where o.organization_id = p_organization_id and o.status = true) then
    raise exception 'Organization % is unknown or inactive.', p_organization_id;
  end if;

  -- ⚠️ THE SAME ORACLE admin.role's OWN role_insert/role_update RLS POLICIES USE. Enabling a role
  --    for an organization is the same authority as creating one there.
  if not admin.fn_can_create_role(p_organization_id, v_role.application_id) then
    raise exception 'You do not have permission to enable role % for organization %.', p_role_id, p_organization_id
      using errcode = '42501';
  end if;

  -- ⚠️ "WHERE ITS APPLICATION IS PROVISIONED" -- the literal requirement. Reuses the existing
  --    ancestor-aware entitlement oracle rather than re-deriving it here.
  if not admin.fn_effective_organization_application(p_organization_id, v_role.application_id) then
    raise exception 'Application % is not provisioned to organization %.', v_role.application_id, p_organization_id;
  end if;

  select organization_role_id, status into v_existing_id, v_existing_status
  from admin.organization_role
  where organization_id = p_organization_id and role_id = p_role_id;

  if found and v_existing_status = true then
    v_outcome := 'already_enabled';
    v_new_id := v_existing_id;
  elsif found then
    update admin.organization_role
    set status = true, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
    where organization_role_id = v_existing_id;
    v_outcome := 'reactivated';
    v_new_id := v_existing_id;
  else
    insert into admin.organization_role (organization_id, role_id, status, created_by, updated_by)
    values (p_organization_id, p_role_id, true, admin.fn_legacy_user_id_for(v_caller_auth), admin.fn_legacy_user_id_for(v_caller_auth))
    returning organization_role_id into v_new_id;
    v_outcome := 'enabled';
  end if;

  return jsonb_build_object(
    'organization_role_id', v_new_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'outcome', v_outcome
  );
end;
$function$;

comment on function admin.fn_enable_role_for_organization(bigint, bigint) is
  '20260930354000: the missing write path for admin.organization_role. Idempotent -- reactivates an existing disabled row rather than duplicating it. Authorization and application-provisioning checks mirror admin.fn_can_create_role and admin.fn_effective_organization_application exactly; no new rule is introduced.';

revoke all on function admin.fn_enable_role_for_organization(bigint, bigint) from public, anon, service_role;
grant execute on function admin.fn_enable_role_for_organization(bigint, bigint) to authenticated;

create or replace function admin.fn_disable_role_for_organization(p_organization_id bigint, p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_auth uuid := auth.uid();
  v_role admin.role%rowtype;
  v_row_id bigint;
begin
  if v_caller_auth is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  select * into v_role from admin.role where role_id = p_role_id;
  if not found then
    raise exception 'Role % is unknown.', p_role_id;
  end if;

  if not admin.fn_can_create_role(p_organization_id, v_role.application_id) then
    raise exception 'You do not have permission to disable role % for organization %.', p_role_id, p_organization_id
      using errcode = '42501';
  end if;

  -- ⚠️ DEACTIVATE, NEVER DELETE -- and never touch existing admin.user_role grants. This only
  --    blocks FUTURE fn_assign_access calls for this (organization, role) pair; retroactively
  --    revoking access already granted is fn_remove_access's job, made deliberately, not a side
  --    effect of this one.
  update admin.organization_role
  set status = false, updated_at = now(), updated_by = admin.fn_legacy_user_id_for(v_caller_auth)
  where organization_id = p_organization_id and role_id = p_role_id and status = true
  returning organization_role_id into v_row_id;

  return jsonb_build_object(
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'outcome', case when v_row_id is null then 'already_disabled' else 'disabled' end
  );
end;
$function$;

comment on function admin.fn_disable_role_for_organization(bigint, bigint) is
  '20260930354000: deactivates (never deletes) an organization''s enablement of a role. Does not touch existing admin.user_role grants -- see fn_remove_access for revoking those.';

revoke all on function admin.fn_disable_role_for_organization(bigint, bigint) from public, anon, service_role;
grant execute on function admin.fn_disable_role_for_organization(bigint, bigint) to authenticated;

do $postcheck$
begin
  if to_regprocedure('admin.fn_enable_role_for_organization(bigint,bigint)') is null
     or to_regprocedure('admin.fn_disable_role_for_organization(bigint,bigint)') is null then
    raise exception '20260930354000 post-condition failed: both functions must exist.';
  end if;
  if has_function_privilege('anon', 'admin.fn_enable_role_for_organization(bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_enable_role_for_organization(bigint,bigint)', 'EXECUTE')
     or has_function_privilege('anon', 'admin.fn_disable_role_for_organization(bigint,bigint)', 'EXECUTE')
     or has_function_privilege('service_role', 'admin.fn_disable_role_for_organization(bigint,bigint)', 'EXECUTE') then
    raise exception '20260930354000 post-condition failed: an unintended role can execute one of these functions.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_enable_role_for_organization(bigint,bigint)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'admin.fn_disable_role_for_organization(bigint,bigint)', 'EXECUTE') then
    raise exception '20260930354000 post-condition failed: authenticated must be able to execute both functions.';
  end if;
end $postcheck$;

commit;

notify pgrst, 'reload schema';

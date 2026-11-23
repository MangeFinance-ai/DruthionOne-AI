-- Druthion One -- impersonation is restricted to Platform Root and ORG_ADMIN, by role identity.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- fn_start_impersonation_session authorizes on ONE thing: does the initiator hold the
-- IMPERSONATION interface in the target organization, via fn_effective_interface_privileges.
-- That is the ordinary privilege model, and for this one capability the ordinary model is too
-- wide -- any role an administrator granted IMPERSONATION to could act as any user in the
-- organization. Impersonation is not a feature you delegate by checkbox.
--
-- This migration adds a second, narrower condition ON TOP of the existing grant check. Both must
-- hold:
--   a. Platform Root (the global ADMIN role) may impersonate anywhere in the tree.
--   b. A holder of the global ORG_ADMIN template may impersonate only inside the subtree
--      anchored at an organization where they hold it.
--   c. Nobody else, ever, regardless of what IMPERSONATION grants they were given.
--
-- ⚠️ THE EXISTING AUTHORIZATION LOGIC IS NOT CHANGED, ONLY NARROWED. The grant check, the
--    self-impersonation refusal, the target-membership check, fn_impersonation_scope and the
--    app_audit.impersonation_audit write are reproduced exactly as they are live. A role gate is
--    added; nothing is loosened, and no existing refusal is removed.
--
-- ⚠️ THE SUBTREE TEST REUSES fn_authorized_organizations' ANCHOR SEMANTICS rather than walking
--    the tree again -- the same source fn_create_descendant_organization relies on to decide
--    what a tenant administrator may reach. Its anchor_organization_id column is what makes
--    "their OWN subtree" a question already answered elsewhere in this schema.
--
-- ⚠️ NOTE: UNTIL 20260929100000 RAN, THIS FUNCTION COULD NEVER SUCCEED AT ALL. The IMPERSONATION
--    interface did not exist, so the grant check was unsatisfiable for everyone including Root.
--    That migration registers it; this one decides who may actually use it.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260929100400_impersonation_role_gate_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_start_impersonation_session(bigint, bigint, text)') is null then
    raise exception 'admin.fn_start_impersonation_session(bigint, bigint, text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_impersonation_scope(bigint, bigint, bigint)') is null then
    raise exception 'admin.fn_impersonation_scope(bigint, bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_authorized_organizations()') is null then
    raise exception 'admin.fn_authorized_organizations() does not exist. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'IMPERSONATION') then
    raise exception 'The IMPERSONATION interface is not registered -- run 20260929100000 first. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- May this user impersonate into this organization at all?
-- ============================================================================
-- Separated from the session routine so the rule can be read, tested and called on its own --
-- the frontend needs the same answer to decide whether to offer the action.
create or replace function admin.fn_may_impersonate_in_org(p_user_id bigint, p_organization_id bigint)
returns boolean
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_org_admin_role bigint;
begin
  if p_user_id is null or p_organization_id is null then
    return false;
  end if;

  -- (a) Platform Root: the whole tree. fn_user_holds_admin_role already requires the global
  --     ADMIN role anchored at the provider, so this is not a name comparison.
  if admin.fn_user_holds_admin_role(p_user_id) then
    return exists (
      select 1 from admin.organization
      where organization_id = p_organization_id and status = true
    );
  end if;

  -- (b) ORG_ADMIN: their own subtree only.
  select role_id into v_org_admin_role
  from admin.role
  where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    return false;
  end if;

  -- The target organization must appear in the initiator's authorized scope, anchored at an
  -- organization where they actually hold ORG_ADMIN. `anchor_organization_id` is the
  -- organization the scope row was granted FROM, so requiring an active ORG_ADMIN user_role at
  -- that anchor is what confines this to a subtree they administer rather than merely one they
  -- can see.
  return exists (
    select 1
    from admin.fn_authorized_organizations() ao
    join admin.user_role ur
      on ur.user_id = p_user_id
     and ur.role_id = v_org_admin_role
     and ur.organization_id = ao.anchor_organization_id
     and ur.status = true
    where ao.organization_id = p_organization_id
      and ao.status = true
  );
end;
$function$;

revoke all on function admin.fn_may_impersonate_in_org(bigint, bigint) from public;
grant execute on function admin.fn_may_impersonate_in_org(bigint, bigint) to authenticated;

-- ============================================================================
-- PART 2 -- The session routine, with the gate layered on.
-- ============================================================================
create or replace function admin.fn_start_impersonation_session(p_target_user_id bigint, p_organization_id bigint, p_reason text)
returns uuid
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_initiator_id bigint;
  v_has_impersonation_grant boolean;
  v_target_in_org boolean;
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

  -- UNCHANGED: the ordinary interface-grant check.
  select exists (
    select 1
    from admin.fn_effective_interface_privileges(v_initiator_id, p_organization_id) fp
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ai.interface_code = 'IMPERSONATION'
  ) into v_has_impersonation_grant;

  if not v_has_impersonation_grant then
    raise exception 'You do not have permission to impersonate users in this organization.';
  end if;

  -- ⚠️ THE ADDED GATE, AND IT IS AN AND, NOT AN OR. Deliberately narrower than the general
  --    privilege model: holding the IMPERSONATION grant is necessary and NOT sufficient. Only
  --    Platform Root (anywhere) and an ORG_ADMIN holder (inside their own subtree) get past
  --    this, so granting IMPERSONATION to some other role cannot widen it.
  if not admin.fn_may_impersonate_in_org(v_initiator_id, p_organization_id) then
    raise exception 'Only Platform Root, or an Organization Admin acting within their own organization''s subtree, may impersonate users.';
  end if;

  -- UNCHANGED from here down.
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

  -- The audit row records the REAL actor (v_initiator_id, resolved from auth.uid()) and the
  -- target separately -- impersonation must never make the actor unrecoverable.
  insert into app_audit.impersonation_audit
    (session_id, initiator_user_id, target_user_id, organization_id, reason, effective_scope, start_time, outcome)
  values
    (v_session_id, v_initiator_id, p_target_user_id, p_organization_id, p_reason, v_scope, now(), 'STARTED');

  return v_session_id;
end;
$function$;

revoke all on function admin.fn_start_impersonation_session(bigint, bigint, text) from public;
grant execute on function admin.fn_start_impersonation_session(bigint, bigint, text) to authenticated;

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_may_impersonate_in_org(bigint, bigint)') is null then
    raise exception 'POST-CONDITION FAILED: fn_may_impersonate_in_org was not created.';
  end if;
  if not has_function_privilege('authenticated', 'admin.fn_start_impersonation_session(bigint, bigint, text)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_start_impersonation_session.';
  end if;
  if has_function_privilege('anon', 'admin.fn_may_impersonate_in_org(bigint, bigint)', 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute the impersonation gate -- it must not.';
  end if;
  -- Null arguments fail closed.
  if admin.fn_may_impersonate_in_org(null, 2) or admin.fn_may_impersonate_in_org(1, null) then
    raise exception 'POST-CONDITION FAILED: the gate returned true for a null argument.';
  end if;
  raise notice 'Impersonation is now gated on Platform Root or ORG_ADMIN in addition to the IMPERSONATION grant.';
end $$;

commit;

notify pgrst, 'reload schema';

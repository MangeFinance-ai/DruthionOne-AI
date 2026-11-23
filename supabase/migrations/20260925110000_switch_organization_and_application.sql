-- Druthion One -- fn_switch_organization / fn_switch_application.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- src/features/auth/services/organization-context.service.ts has called these two RPCs since
-- Rao's organization-context work (1e88bce) -- callSwitchOrganization / callSwitchApplication --
-- and AuthContext's loadOrganizationContext/switchOrganization/switchApplication all depend on
-- them. Neither function exists as a migration anywhere in this repository's tracked history;
-- docs/ORGANIZATION-IDENTITY-DECISION.md and supabase/audits/organization_context_asbuilt_audit.sql
-- both document this gap explicitly -- they were hand-created directly against a live database
-- and never captured. This migration is that missing capture, written from user_context's actual
-- live column list (user_id, active_organization_id, active_application_id, updated_at -- read via
-- information_schema, not guessed) and from the two functions' documented call contract in
-- organization-context.service.ts.
--
-- ============================================================================
-- THE SECURITY-SENSITIVE PART
-- ============================================================================
-- docs/ORGANIZATION-IDENTITY-DECISION.md section 5 warns explicitly: a switch RPC that writes
-- user_context without re-validating real membership is a cross-tenant hole. Both functions below
-- validate before writing -- fn_switch_organization requires an active user_organization row (or
-- confirmed-administrator status, matching getAllActiveOrganizationsForAdmin's own "sees every
-- organization" rule); fn_switch_application requires the application to actually be provisioned
-- to, and authorized for the caller in, the organization already active in user_context -- the
-- same organization_application / organization_role / user_role / role_application intersection
-- getAuthorizedApplicationsForOrganization already computes client-side for display. Switching
-- organization always clears active_application_id, matching AuthContext's own documented
-- assumption ("switchOrganization... clears the active application").
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260925110000_switch_organization_and_application_rollback.sql

begin;

do $$
begin
  if to_regclass('admin.user_context') is null then
    raise exception 'admin.user_context does not exist on this database. Nothing was changed.';
  end if;
  if to_regclass('admin.user_organization') is null then
    raise exception 'admin.user_organization does not exist on this database. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_user_id()') is null then
    raise exception 'fn_caller_user_id() does not exist -- apply 20260906150000_access_control_workspace.sql first. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() does not exist -- apply 20260906150000_access_control_workspace.sql first. Nothing was changed.';
  end if;
end $$;

create or replace function admin.fn_switch_organization(p_organization_id bigint)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_user_id bigint;
  v_is_admin boolean;
  v_is_member boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id and status = true) then
    raise exception 'Organization % is unknown or inactive.', p_organization_id;
  end if;

  v_is_admin := admin.fn_is_confirmed_administrator();
  select exists (
    select 1 from admin.user_organization
    where user_id = v_user_id and organization_id = p_organization_id and status = true
  ) into v_is_member;

  -- Fail closed: a confirmed administrator may switch into any active organization (matching
  -- getAllActiveOrganizationsForAdmin's own "sees every organization" rule); everyone else must
  -- hold a real, active user_organization membership. Never trust the client's claim alone.
  if not (v_is_admin or v_is_member) then
    raise exception 'You are not a member of this organization.';
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, p_organization_id, null, now())
  on conflict (user_id) do update
  set active_organization_id = excluded.active_organization_id,
      active_application_id = null,
      updated_at = now();
end;
$$;

comment on function admin.fn_switch_organization(bigint) is
  'Sets the caller''s active organization in user_context, clearing active_application_id -- refuses unless the caller holds an active user_organization membership in that organization or is a confirmed System Administrator. Called by organization-context.service.ts''s callSwitchOrganization.';

revoke all on function admin.fn_switch_organization(bigint) from public;
grant execute on function admin.fn_switch_organization(bigint) to authenticated;

create or replace function admin.fn_switch_application(p_application_id bigint)
returns void
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_is_admin boolean;
  v_is_authorized boolean;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where user_id = v_user_id;
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  if not exists (
    select 1 from admin.organization_application
    where organization_id = v_active_org_id and application_id = p_application_id and status = true
  ) then
    raise exception 'Application % is not provisioned to the active organization.', p_application_id;
  end if;

  v_is_admin := admin.fn_is_confirmed_administrator();

  -- Same intersection getAuthorizedApplicationsForOrganization already computes client-side for
  -- display (organization_application -> organization_role -> user_role -> role_application) --
  -- re-derived here as the actual authorization boundary, never trusted from what the client
  -- merely displayed.
  select exists (
    select 1
    from admin.user_role ur
    join admin.organization_role orole
      on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
    join admin.role_application ra
      on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
    where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
  ) into v_is_authorized;

  if not (v_is_admin or v_is_authorized) then
    raise exception 'You are not authorized to use this application in the active organization.';
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$$;

comment on function admin.fn_switch_application(bigint) is
  'Sets the caller''s active application in user_context, scoped to whichever organization is already active there -- refuses unless the application is provisioned to that organization and the caller is authorized for it there (or is a confirmed System Administrator). Called by organization-context.service.ts''s callSwitchApplication.';

revoke all on function admin.fn_switch_application(bigint) from public;
grant execute on function admin.fn_switch_application(bigint) to authenticated;

alter table admin.user_context enable row level security;
drop policy if exists user_context_select on admin.user_context;
create policy user_context_select on admin.user_context for select to authenticated
  using (user_id = admin.fn_caller_user_id());
-- No insert/update/delete policy: writes happen only inside the two security-definer functions
-- above, matching the impersonation_audit / password_admin_audit pattern already used in this
-- schema for tables no direct client write should ever reach.

commit;

notify pgrst, 'reload schema';

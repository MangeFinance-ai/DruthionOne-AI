-- Druthion One -- let a confirmed administrator switch into an application they hold an
-- explicit, real grant for, not just ROOT.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Reported live: admin@druthion.com (Platform Root, organization_id 2 = Druthion Platform
-- Operations / DRUTHI-ROOT) cannot use "Switch Application" for Dhruti.ai, MFIN or Workforce
-- Ops -- every attempt fails with "Platform administrators use the Administration application
-- from Druthion Platform Operations." fn_switch_application's admin branch
-- (20260927201200_switch_application_effective_entitlement.sql) refuses every application
-- except ROOT for a confirmed administrator, unconditionally -- no exception for an application
-- the administrator is ALSO, separately, really and explicitly granted.
--
-- Confirmed live: this administrator holds role_id 2 ("PLATFORM_OPS_FULL_ACCESS", an
-- organization-owned role at Druthion Platform Operations) with 91 active, real
-- admin.user_role rows spanning every MFIN, Workforce Ops and Dhruti.ai interface, assigned at
-- both organization_id 2 (Druthion Platform Operations) and 3 (Druthion Operations, its own
-- child -- not a customer). That role was deliberately provisioned through the ordinary
-- role/privilege system and is currently inert: fn_switch_application's ROOT-only ceiling
-- refuses the switch before the grant is ever consulted.
--
-- Fix: authorize the switch if EITHER of the two paths that already exist say yes --
--   1. ROOT, from within Druthion Platform Operations (unchanged, the platform-administration
--      path), OR
--   2. the ordinary role-based check every non-administrator already goes through: an active
--      user_role, in the ACTIVE organization, for a role that organization has enabled
--      (organization_role) and that carries the requested application (role_application).
-- This is additive, not a widened ceiling: it takes effect only where a real, explicit grant
-- already exists in the active organization -- the exact shape 20260927200600's own "ceiling,
-- not an extra arm" comment was written to prevent a BLANKET admin-role_application grant from
-- bypassing, which this is not (PLATFORM_OPS_FULL_ACCESS is a separate, organization-scoped
-- role, granted explicitly, not the ADMIN role's own implicit application list). And it stays
-- safe cross-tenant for the same reason it always has: fn_switch_organization independently
-- confines a confirmed administrator to Druthion Platform Operations as their own active
-- organization, so this can never be reached with a customer organization active.
--
-- Schema: admin. Reversible:
--   supabase/rollbacks/20260928100000_switch_application_explicit_grant_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_switch_application(bigint)') is null then
    raise exception 'admin.fn_switch_application(bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint, bigint)') is null then
    raise exception 'admin.fn_effective_organization_application(bigint, bigint) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_is_confirmed_administrator_in_org(bigint)') is null then
    raise exception 'admin.fn_is_confirmed_administrator_in_org(bigint) does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- The fix. Same shape as the live function (application-provisioned check first, then
-- authorization), with the ordinary role-based check computed once and OR'd into the admin
-- branch instead of being unreachable for a confirmed administrator.
-- ============================================================================
create or replace function admin.fn_switch_application(p_application_id bigint)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_active_org_id bigint;
  v_authorized boolean;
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

  -- Unchanged, and deliberately ahead of the branch: an application that is not provisioned to
  -- the active organization is refused for everyone, Platform Root included.
  if not admin.fn_effective_organization_application(
    v_active_org_id,
    p_application_id
  ) then
    raise exception 'Application % is not available to the active organization.', p_application_id;
  end if;

  -- The ordinary path: an active user_role, in THIS organization, for a role this organization
  -- has enabled, that carries the requested application. Computed once -- everyone, confirmed
  -- administrator or not, is authorized by this alone when it is true.
  select exists (
    select 1
    from admin.user_role ur
    join admin.organization_role orole
      on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
    join admin.role_application ra
      on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
    where ur.user_id = v_user_id and ur.organization_id = v_active_org_id and ur.status = true
  ) into v_authorized;

  if admin.fn_is_confirmed_administrator() then
    -- ⚠️ ADDITIVE, NOT A WIDER CEILING. See the header: this OR's in the SAME ordinary check
    --    above, which only ever fires on a real, explicit grant in the active organization --
    --    it does not touch fn_switch_organization's own confinement of Platform Root to
    --    Druthion Platform Operations, so no customer organization is reachable through this.
    v_authorized :=
      v_authorized
      or (
        admin.fn_is_confirmed_administrator_in_org(v_active_org_id)
        and exists (
          select 1 from admin.application a
          where a.application_id = p_application_id
            and a.application_code = 'ROOT'
            and a.status = true
        )
      );

    if not v_authorized then
      raise exception 'Platform administrators use the Administration application from Druthion Platform Operations, or an application explicitly granted to them in the active organization.';
    end if;
  else
    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  insert into admin.user_context (user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, v_active_org_id, p_application_id, now())
  on conflict (user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$;

revoke all on function admin.fn_switch_application(bigint) from public;
grant execute on function admin.fn_switch_application(bigint) to authenticated;

-- ============================================================================
-- PART 2 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_sig constant text := 'admin.fn_switch_application(bigint)';
begin
  if to_regprocedure(v_sig) is null then
    raise exception 'POST-CONDITION FAILED: fn_switch_application was not created.';
  end if;
  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: authenticated cannot execute fn_switch_application.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'POST-CONDITION FAILED: anon can execute fn_switch_application -- it must not.';
  end if;
  raise notice 'admin.fn_switch_application updated: a confirmed administrator with an explicit, real grant for an application in the active organization may now switch to it.';
end $$;

commit;

notify pgrst, 'reload schema';

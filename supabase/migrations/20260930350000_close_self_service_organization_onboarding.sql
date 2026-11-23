-- Druthion One -- close the self-service organization-onboarding privilege-escalation gap.
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
-- admin.fn_complete_organization_onboarding (the RPC behind /signup -> OrganizationSetupPage,
-- src/features/auth/services/organization-onboarding.service.ts) authenticates the caller
-- (auth.uid() IS NOT NULL) and checks their session is not flagged for a forced password
-- change, but never asks WHETHER they are allowed to create an organization at all. Any
-- authenticated user -- including one who signed up moments earlier through the fully public,
-- repeatable signup-user Edge Function -- can call it directly and become the FULL_ACCESS
-- administrator of a brand-new organization they name themselves. Confirmed live: its EXECUTE
-- grant is `to authenticated` with no other gate (20260925100000_self_service_signup_and_onboarding.sql),
-- and its body (re-read live via pg_get_functiondef, matches
-- 20260930340000_forced_password_change_guard_gap_closure.sql's PART for this function) has no
-- admin.fn_can_create_organization call and no role check anywhere.
--
-- ⚠️ THE ORGANIZATION CREATED HERE ALWAYS HANGS OFF THE PLATFORM PROVIDER. The function delegates
--    to admin.fn_create_tenant_organization, whose own contract (quoted in this function's body)
--    is that it "resolves the platform provider internally, writes parent_organization_id
--    itself" -- there is no caller-supplied parent. So the one authorization question that
--    matters here is exactly the one admin.fn_can_create_organization already answers for a
--    child of the provider: a confirmed System Administrator may always create one; anyone else
--    needs explicit access to the provider organization plus ORGANIZATIONS/CREATE there, which
--    an ordinary self-signed-up user (organization_id IS NULL, no membership anywhere) can never
--    have. This is the SAME oracle the properly-gated "Create Organization" wizard
--    (admin.fn_complete_organization_setup, onboard-organization Edge Function) already uses --
--    not a new, parallel rule.
--
-- ⚠️ THIS MAKES THE FUNCTION UNREACHABLE FOR EVERYONE, BY DESIGN, NOT AN OVERSIGHT. A confirmed
--    System Administrator passes the new check but then fails the function's own pre-existing
--    "This account already belongs to an organization" guard (a System Administrator always
--    already belongs to the provider organization). An ordinary user fails the new check outright.
--    That is the intended outcome: this task retires self-service "sign up and create your own
--    organization" as a user journey entirely (see the paired frontend change removing the
--    sign-in page's link and blocking the /signup route) -- the function is kept, not dropped,
--    only because dropping a SECURITY DEFINER function a client might still reference mid-flight
--    is unnecessary churn; a REVOKE would be equally effective but harder to reverse cleanly if a
--    future, deliberately-scoped self-service path is ever reintroduced.
--
-- Reversible: supabase/rollbacks/20260930350000_close_self_service_organization_onboarding_rollback.sql
--
-- Do NOT weaken, defer, or bypass this check "for now" -- see CLAUDE.md Rule 2.

begin;

-- ============================================================================================
-- PART 0 -- pre-image capture, by oid (a CREATE OR REPLACE keeps the oid; a DROP+recreate would
-- change it, which the postcondition's oid re-check below would also catch).
-- ============================================================================================
create temporary table _p350_pre on commit drop as
select p.oid as fn_oid,
       p.oid::regprocedure::text as signature,
       md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p
where p.oid = to_regprocedure(
  'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'
);

-- ============================================================================================
-- PART 1 -- preflight
-- ============================================================================================
do $preflight$
declare
  v_old_md5 text;
begin
  if (select count(*) from _p350_pre) <> 1 then
    raise exception 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[]) was not found with the expected signature. Nothing was changed.';
  end if;

  if to_regprocedure('admin.fn_can_create_organization(bigint)') is null then
    raise exception 'admin.fn_can_create_organization(bigint) does not exist -- the authorization oracle this fix depends on is missing. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_provider_organization_id()') is null then
    raise exception 'admin.fn_provider_organization_id() does not exist. Nothing was changed.';
  end if;

  select body_md5 into v_old_md5 from _p350_pre;
  raise notice 'Preflight passed. Current admin.fn_complete_organization_onboarding body md5 = %.', v_old_md5;
end $preflight$;

-- ============================================================================================
-- PART 2 -- the fix: one authorization check, inserted before any lookup or write, otherwise
-- byte-identical to the live body captured above.
-- ============================================================================================
create or replace function admin.fn_complete_organization_onboarding(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text, p_application_ids bigint[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_auth_id uuid := auth.uid();
  v_user_id bigint;
  v_existing_org_id bigint;
  v_org_id bigint;
  v_role_id bigint;
  v_role_code text;
  v_full_access_privilege_id bigint;
  v_invalid_application_ids bigint[];
  v_default_application_id bigint;
  v_default_application_route text;
begin
  if v_caller_auth_id is null then
    raise exception 'Not authenticated.';
  end if;

  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  -- ⚠️ 20260930350000: THE FIX. This function always creates a direct child of the platform
  --    provider (admin.fn_create_tenant_organization's own contract, unchanged below) -- so the
  --    correct question is exactly what admin.fn_can_create_organization already answers for
  --    that parent: a confirmed System Administrator may always proceed; anyone else needs
  --    explicit access to the provider organization plus ORGANIZATIONS/CREATE there. Checked
  --    before any lookup or write, not just before the mutating statements, so a denied caller
  --    learns nothing about whether their email/org-code collides with existing data.
  if not admin.fn_can_create_organization(admin.fn_provider_organization_id()) then
    raise exception 'You are not authorized to create an organization.' using errcode = '42501';
  end if;

  select user_id, organization_id into v_user_id, v_existing_org_id
  from admin.app_user
  where auth_user_id = v_caller_auth_id and status = true;

  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if v_existing_org_id is not null then
    raise exception 'This account already belongs to an organization.';
  end if;

  if p_organization_code is null or btrim(p_organization_code) = '' then
    raise exception 'Organization code is required.';
  end if;
  if p_organization_name is null or btrim(p_organization_name) = '' then
    raise exception 'Organization name is required.';
  end if;
  if p_country_id is null or p_state_id is null or p_city_id is null then
    raise exception 'Country, state, and city are required.';
  end if;
  if p_application_ids is null or array_length(p_application_ids, 1) is null then
    raise exception 'Select at least one application.';
  end if;

  if exists (select 1 from admin.organization where organization_code = upper(btrim(p_organization_code))) then
    raise exception 'Organization code % is already in use.', upper(btrim(p_organization_code));
  end if;

  select array_agg(a) into v_invalid_application_ids
  from unnest(p_application_ids) as a
  where not exists (select 1 from admin.application where application_id = a and status = true);
  if v_invalid_application_ids is not null then
    raise exception 'One or more selected applications are invalid.'
      using detail = jsonb_build_object('rejected_application_ids', v_invalid_application_ids)::text;
  end if;

  select privilege_id into v_full_access_privilege_id from admin.privilege where privilege_code = 'FULL_ACCESS';
  if v_full_access_privilege_id is null then
    raise exception 'The FULL_ACCESS privilege is not configured in this environment.';
  end if;

  -- The canonical tenant organization is created by the D2-owned primitive, which resolves
  -- the platform provider internally, writes parent_organization_id itself, and takes
  -- display_order as the next position among the PROVIDER'S CHILDREN under a
  -- transaction-scoped advisory lock. Code/name normalisation, the required-field guards
  -- and the duplicate-code refusal moved with it and are unchanged in wording.
  --
  -- ⚠️ A SCALAR ASSIGNMENT, NEVER A PREDICATE. fn_create_tenant_organization is VOLATILE;
  --    placing it in a WHERE clause would have PostgreSQL evaluate it once per scanned row,
  --    and the second evaluation fails with "Organization code X is already in use".
  --
  -- ⚠️ NO GRANT IS NEEDED AND NONE IS MADE. The primitive is executable by postgres only.
  --    This function is SECURITY DEFINER owned by postgres, and EXECUTE on a nested call is
  --    checked against the definer, not the session role. authenticated and service_role
  --    still cannot reach the primitive directly.
  --
  -- Same transaction, so onboarding stays atomic: if the membership, role or application
  -- provisioning below fails, the organization row rolls back with the whole call.
  v_org_id := admin.fn_create_tenant_organization(
                p_organization_code,
                p_organization_name,
                p_organization_type,
                p_country_id,
                p_state_id,
                p_city_id,
                p_time_zone,
                p_currency_code,
                p_currency_symbol);

  update admin.app_user set organization_id = v_org_id where user_id = v_user_id;

  -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED (v_caller_auth_id = auth.uid(), the same login this
  --    function selected app_user by above). This is the self-service signup path; the raw INSERT would
  --    have violated the new NOT NULL.
  insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status)
  values (v_user_id, v_caller_auth_id, v_org_id, true, true);

  v_default_application_id := p_application_ids[1];

  -- ⚠️ MOVED HERE, AND THE ORDER IS AN INTEGRITY REQUIREMENT, NOT A PREFERENCE.
  --    admin.role carries trg_protect_role_scope, whose function refuses any
  --    organization-owned role whose (organization_id, application_id) pair is not
  --    ALREADY provisioned in admin.organization_application with status true. This
  --    exact block used to run three statements later, so every signup failed at the
  --    role INSERT with "Application % is not provisioned to organization %." -- the
  --    trigger was correct and onboarding was writing in the wrong order.
  --
  --    ⚠️ THE TRIGGER IS NOT WEAKENED, DEFERRED OR BYPASSED, AND MUST NOT BE. It is a
  --       real invariant: a role may not grant access to an application the
  --       organization does not hold. The write order moved to satisfy it.
  --
  --    This is the SAME statement, relocated -- not a second provisioning path. There
  --    is exactly one INSERT into admin.organization_application in this function, and
  --    the probe asserts that.
  --
  --    v_default_application_id is already assigned above, so is_default is computed
  --    from the same value the role INSERT is about to use.
  insert into admin.organization_application (organization_id, application_id, status, is_default, provisioned_at, provisioned_by, created_by, updated_by)
  select v_org_id, a, true, (a = v_default_application_id), now(), v_caller_auth_id, v_caller_auth_id, v_caller_auth_id
  from unnest(p_application_ids) as a;

  v_role_code := upper(btrim(p_organization_code)) || '_ADMIN';
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values (v_role_code, 'Organization Administrator', 'Root administrator for ' || btrim(p_organization_name) || ', created at signup.', v_org_id, v_default_application_id, true)
  returning role_id into v_role_id;

  insert into admin.organization_role (organization_id, role_id, status)
  values (v_org_id, v_role_id, true);

  insert into admin.role_application (role_id, application_id, status)
  select v_role_id, a, true from unnest(p_application_ids) as a;

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select v_role_id, ai.interface_id, v_full_access_privilege_id, 'ALLOW', true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED (same reason as the membership INSERT above).
  insert into admin.user_role (user_id, auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
  select v_user_id, v_caller_auth_id, v_role_id, v_org_id, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.application_interface ai
  where ai.application_id = any(p_application_ids) and ai.status = true;

  select route into v_default_application_route from admin.application where application_id = v_default_application_id;

  return jsonb_build_object(
    'organization_id', v_org_id,
    'role_id', v_role_id,
    'default_application_id', v_default_application_id,
    'default_application_route', v_default_application_route
  );
end;
$function$;

comment on function admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[]) is
  '20260930350000: gated by admin.fn_can_create_organization(admin.fn_provider_organization_id()) before any lookup or write. Self-service "sign up and create your own organization" is retired as a user journey -- this leaves an ordinary caller denied and a confirmed System Administrator blocked one line later by the pre-existing "already belongs to an organization" guard, which is the intended, defense-in-depth outcome, not a bug. See migration header for the full analysis.';

-- ============================================================================================
-- PART 3 -- postconditions
-- ============================================================================================
do $postcheck$
declare
  v_oid oid := to_regprocedure(
    'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'
  );
  v_src text;
  v_pre_oid oid;
begin
  select fn_oid into v_pre_oid from _p350_pre;
  if v_oid is null then
    raise exception 'Postcondition failed: admin.fn_complete_organization_onboarding no longer resolves with the expected signature. Rolling back.';
  end if;
  if v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: the function oid changed (a DROP+recreate happened instead of CREATE OR REPLACE). Rolling back.';
  end if;

  select prosrc into v_src from pg_proc where oid = v_oid;
  if v_src not like '%fn_can_create_organization(admin.fn_provider_organization_id())%' then
    raise exception 'Postcondition failed: the new authorization guard is not present in the replaced body. Rolling back.';
  end if;
  if v_src not like '%fn_create_tenant_organization(%' then
    raise exception 'Postcondition failed: the organization-creation call is missing from the replaced body -- this migration must change only the authorization guard. Rolling back.';
  end if;

  -- Grants unchanged: still authenticated-only, no widening.
  if not exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_complete_organization_onboarding'
      and grantee = 'authenticated' and privilege_type = 'EXECUTE'
  ) then
    raise exception 'Postcondition failed: authenticated no longer has EXECUTE on admin.fn_complete_organization_onboarding -- this migration must not change grants. Rolling back.';
  end if;
  if exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_complete_organization_onboarding'
      and grantee in ('anon', 'public')
  ) then
    raise exception 'Postcondition failed: anon/public unexpectedly holds a grant on admin.fn_complete_organization_onboarding. Rolling back.';
  end if;

  raise notice 'Postconditions passed. admin.fn_complete_organization_onboarding now requires admin.fn_can_create_organization before any lookup or write.';
end $postcheck$;

commit;

-- SERVER-ENFORCED forced password change: a session that must still change its temporary password can reach NOTHING.
--
-- DEPENDS ON 20260930230000 (it replaces two of that migration's functions). NOT APPLIED to any database. Do not apply until Backend
-- Phase 1 has been rehearsed on a scratch copy; this file is part of that rehearsal, after 270000.
-- ROLLBACK: supabase/rollbacks/20260930280000_server_enforced_password_change_guard_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS
-- ============================================================================================
--   Until now the temporary-password rule was a ROUTE GUARD ONLY: AuthContext showed the Change-password screen and hid the app. The flag
--   (auth.users.raw_app_meta_data.must_change_password) was never checked by the database, so a user holding a temporary password could
--   call any PostgREST table or RPC directly with their own token and be served exactly as if they had already changed it.
--
-- ============================================================================================
-- WHAT THIS FILE DOES -- one rule, enforced at every boundary the database owns
-- ============================================================================================
--   THE RULE  admin.fn_session_must_change_password() is TRUE when EITHER
--               (a) the request's own JWT carries app_metadata.must_change_password = true   -- a token issued WHILE flagged stays denied
--                   after the flag is cleared, until the session is REFRESHED (so a token stolen with the temporary password dies with it), OR
--               (b) auth.users.raw_app_meta_data.must_change_password = true for auth.uid()   -- so a token issued BEFORE an administrator set
--                   a temporary password is denied from that moment, not up to an hour later.
--             app_metadata only: user_metadata is user-editable and is never read. Anonymous and service-role requests are never "flagged".
--
--   LAYER 1  PostgREST pre-request hook  admin.fn_pre_request_guard()  -> EVERY table, view and RPC request by a flagged signed-in user is
--            refused (42501 -> HTTP 403) before any query runs. This is the only layer that covers functions that neither read a table nor
--            check a privilege. It is a role setting (ALTER ROLE authenticator SET pgrst.db_pre_request) plus a config reload. The
--            migration fails if it cannot install and verify that platform setting; a partially guarded deployment is not accepted.
--   LAYER 2  a RESTRICTIVE row-level-security policy, `must_change_password_guard`, on EVERY row-security-enabled table in admin, wfo and
--            mfin, and on storage.objects: a flagged session reads and writes no row even where a permissive policy would admit it.
--   LAYER 3  the RBAC engine: admin.fn_effective_interface_privileges returns nothing for a flagged CALLER (never for a target being
--            evaluated on someone else's behalf), admin.fn_caller_organization_id returns NULL, and the two state-changing self-service
--            routines that authorize on membership rather than privilege (fn_switch_organization / fn_switch_application) refuse it. Every SECURITY DEFINER routine that
--            authorizes through privileges or the active organization therefore refuses a flagged caller on its own.
--   The Edge Functions add a fourth, independent refusal (supabase/functions/_shared/session-guard.ts).
--
--   WHAT IS NOT CHANGED: Supabase Auth's own endpoints (sign-in, sign-out, token refresh, user update) are not PostgREST requests, so a
--   flagged user can still sign out, refresh the session and change the password. change-own-password authenticates through the Auth
--   server (auth.getUser), not through the database, and is the ONLY thing that clears the flag.
--
-- ⚠️ THE HOOK IS A PLATFORM SETTING. Run this migration as a role permitted to ALTER ROLE authenticator and to manage storage.objects
--    policies. Failure at either boundary aborts and rolls back the migration. It also REFUSES to overwrite a different pre-request
--    function; combine that function with this guard explicitly before applying this migration.
-- ⚠️ AVAILABILITY: the hook runs before EVERY API request. It does one JWT-claim read and, for a signed-in user only, one primary-key lookup.
--    If it ever raised for an unrelated reason the API would be down; it is deliberately trivial, and R5d calls it as each role.
-- ⚠️ TABLES WITH ROW SECURITY DISABLED are not touched (enabling it would lock everyone out). For them layer 1 is the only guard, and they were
--    already readable without a grant; ROADMAP.md records that broader RLS pass.

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare
  v_eff text; v_org text; v_swo text; v_swa text; v_cfg text;
begin
  if to_regprocedure('admin.fn_switch_organization(bigint)') is null or to_regprocedure('admin.fn_switch_application(bigint)') is null then
    raise exception '20260930280000 requires 20260930230000 (fn_switch_organization / fn_switch_application).';
  end if;
  if to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception '20260930280000 requires 20260930230000_auth_uuid_identity_core.sql to be applied first.';
  end if;
  if to_regprocedure('auth.uid()') is null or to_regprocedure('auth.jwt()') is null or to_regprocedure('auth.role()') is null then
    raise exception 'auth.uid(), auth.jwt() and auth.role() are required (Supabase Auth).';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_eff from pg_proc p where p.oid = to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)');
  select md5(replace(p.prosrc, E'\r', '')) into v_org from pg_proc p where p.oid = to_regprocedure('admin.fn_caller_organization_id()');
  if v_eff <> 'f5d817c1920188190b07d871506d3a0a' and v_eff <> 'b3ab35c70d508a14f09499c99d296419' then
    raise exception 'admin.fn_effective_interface_privileges has changed since 20260930230000 (current md5 %). Replacing it would overwrite that change.', v_eff;
  end if;
  if v_org <> 'a97d0e2c7c011d7ac022fed922865d64' and v_org <> '128e5f92d3cb0593ec2a6531cd6668a7' then
    raise exception 'admin.fn_caller_organization_id has changed since 20260930230000 (current md5 %). Replacing it would overwrite that change.', v_org;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_swo from pg_proc p where p.oid = to_regprocedure('admin.fn_switch_organization(bigint)');
  select md5(replace(p.prosrc, E'\r', '')) into v_swa from pg_proc p where p.oid = to_regprocedure('admin.fn_switch_application(bigint)');
  if v_swo <> '6ae148e9deb23b87fc8c0642dfc824ef' and v_swo <> '65ebd0e8d3f6d34fb9a41605a92d3835' then
    raise exception 'admin.fn_switch_organization has changed since 20260930230000 (current md5 %). Replacing it would overwrite that change.', v_swo;
  end if;
  if v_swa <> '28eef609b52a35385b1411107a40fd30' and v_swa <> '855b740212ba3b733f5579510fa6bc7f' then
    raise exception 'admin.fn_switch_application has changed since 20260930230000 (current md5 %). Replacing it would overwrite that change.', v_swa;
  end if;
  -- Never overwrite somebody else's pre-request function.
  select c into v_cfg from pg_roles r, unnest(coalesce(r.rolconfig, '{}'::text[])) c where r.rolname = 'authenticator' and c like 'pgrst.db_pre_request=%' limit 1;
  if v_cfg is not null and v_cfg <> 'pgrst.db_pre_request=admin.fn_pre_request_guard' then
    raise exception 'A different PostgREST pre-request function is already configured on role authenticator (%). Refusing to replace it; combine the two by hand.', v_cfg;
  end if;
end $$;

-- PART C2's six targets (below): guards for the confirmed forced-password-change bypasses an independent source-level audit found after this
-- migration was first drafted -- write paths granted to `authenticated` that authorize WITHOUT going through fn_effective_interface_privileges,
-- fn_caller_organization_id, or either switch routine above, and so were never denied by this migration's own PART C. Each guard accepts
-- EITHER its exact pre-audit body OR the guarded body this migration itself writes (a safe re-run).
do $$
declare
  v_md5 text;
begin
  if to_regprocedure('admin.fn_update_own_profile(text,text,text,text,timestamptz)') is null then
    raise exception '20260930280000: admin.fn_update_own_profile(text,text,text,text,timestamptz) does not exist.';
  end if;
  if to_regprocedure('admin.fn_set_organization_status(bigint,boolean,text)') is null then
    raise exception '20260930280000: admin.fn_set_organization_status(bigint,boolean,text) does not exist.';
  end if;
  if to_regprocedure('admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)') is null then
    raise exception '20260930280000: admin.fn_save_organization_application(...) does not exist.';
  end if;
  if to_regprocedure('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)') is null then
    raise exception '20260930280000: admin.fn_onboard_organization(...) does not exist.';
  end if;
  if to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])') is null then
    raise exception '20260930280000: admin.fn_complete_organization_onboarding(...) does not exist.';
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_update_own_profile(text,text,text,text,timestamptz)');
  if v_md5 <> '61781ad591363327dcea851d73f50949' and v_md5 <> '351657518c96947a49b433a17e740ef9' then
    raise exception '20260930280000: admin.fn_update_own_profile has changed since the audit (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_set_organization_status(bigint,boolean,text)');
  if v_md5 <> '405a6022011281136ebabfeb8ec61f83' and v_md5 <> '9db48ab84095651a4f36e1cd378ecf15' then
    raise exception '20260930280000: admin.fn_set_organization_status has changed since the audit (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)');
  if v_md5 <> 'a991aa8a9953a281f440e28e9e70a4a8' and v_md5 <> '25b4bbec522e5e9525f9fa6c57ab0b27' then
    raise exception '20260930280000: admin.fn_save_organization_application has changed since the audit (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)');
  if v_md5 <> '70c99aae6e74636213f5a054e6150460' and v_md5 <> 'a9c40e0caa7930950ad081be6a55b6ce' then
    raise exception '20260930280000: admin.fn_onboard_organization has changed since the audit (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])');
  if v_md5 <> 'a5a9dfdd7ad3d60294f4d2f0e9b2d29c' and v_md5 <> '52d534336b54a9981b7bce6016d9b57a' then
    raise exception '20260930280000: admin.fn_complete_organization_onboarding has changed since the audit (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  if to_regprocedure('wfo.fn_update_my_profile_photo(text,timestamptz)') is null then
    raise exception '20260930280000: wfo.fn_update_my_profile_photo(text,timestamptz) does not exist.';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_update_my_profile_photo(text,timestamptz)');
  if v_md5 <> '7cc8a4e27e5e5b69b203652d11966500' and v_md5 <> '711b88233dda30a1df74906bec8a5d82' then
    raise exception '20260930280000: wfo.fn_update_my_profile_photo has changed since the audit (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: THE RULE
-- ============================================================================================
create or replace function admin.fn_session_must_change_password()
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'auth', 'pg_temp'
as $function$
  select coalesce(
    -- (a) the token itself (issued while flagged): stays denied until the session is refreshed after the change
    (auth.jwt() -> 'app_metadata' ->> 'must_change_password') = 'true'
    -- (b) the account's CURRENT flag: denies a token issued before the flag was set
    or exists (
      select 1 from auth.users u
      where u.id = auth.uid() and (u.raw_app_meta_data ->> 'must_change_password') = 'true'
    ),
    false)
$function$;

-- ============================================================================================
-- PART B: LAYER 1 -- the PostgREST pre-request hook
-- ============================================================================================
-- Called by PostgREST as the REQUEST role (anon, authenticated, service_role), after the JWT claims are set and before the query runs.
-- Only a signed-in ('authenticated') request can be refused; every other role returns immediately.
create or replace function admin.fn_pre_request_guard()
returns void
language plpgsql
stable
security definer
set search_path to 'admin', 'auth', 'pg_temp'
as $function$
begin
  if coalesce(auth.role(), '') <> 'authenticated' then
    return;
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
end;
$function$;

-- ============================================================================================
-- PART C: LAYER 3 -- the RBAC engine (the two functions replaced here are byte-identical to 230000 except for the marked lines)
-- ============================================================================================
create or replace function admin.fn_effective_interface_privileges(p_auth_user_id uuid, p_organization_id bigint)
returns table(interface_id bigint, privilege_id bigint)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with provisioned as materialized (
    select a.application_id
    from admin.application a
    where admin.fn_effective_organization_application(p_organization_id, a.application_id)
  ),
  admin_holder as materialized (
    select admin.fn_user_holds_admin_role(p_auth_user_id) as is_admin
  ),
  granted as (
    select distinct ur.interface_id, rip.privilege_id
    from admin.user_role ur
    join admin.role_interface_privilege rip
      on rip.role_id = ur.role_id
     and rip.interface_id = ur.interface_id
     and rip.status = true
     and rip.effect = 'ALLOW'
    join admin.application_interface ai
      on ai.interface_id = ur.interface_id
    join provisioned pv
      on pv.application_id = ai.application_id
    where ur.auth_user_id = p_auth_user_id
      and ur.organization_id = p_organization_id
      and ur.status = true
  ),
  effective as (
    select g.interface_id, g.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    where p.privilege_code <> 'FULL_ACCESS'
    union
    select g.interface_id, cp.privilege_id
    from granted g
    join admin.privilege p on p.privilege_id = g.privilege_id
    join admin.privilege cp on cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    where p.privilege_code = 'FULL_ACCESS'
    union
    -- Phase 1 Item F: a platform ADMIN's blanket CRUD grant used to require only that the
    -- ORGANIZATION was active -- not that the APPLICATION was actually provisioned to it. That let an
    -- admin resolve full privileges on, e.g., MFIN interfaces inside an organization MFIN was never
    -- provisioned to, purely because MFIN exists globally and is active somewhere. The join to
    -- "provisioned" (which also runs the ancestor-ceiling check) is what closes that.
    select ai.interface_id, cp.privilege_id
    from admin.application_interface ai
    join provisioned pv
      on pv.application_id = ai.application_id
    cross join admin.privilege cp
    cross join admin_holder h
    where cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
      and ai.status = true
      and h.is_admin
  )
  select distinct e.interface_id, e.privilege_id
  from effective e
  where admin.fn_is_organization_effectively_active(p_organization_id)
    -- 280000: a session that must still change its temporary password holds NO privilege at all. Only the CALLER's own effective
    -- privileges are emptied (p_auth_user_id = auth.uid()): the same function is used to evaluate ANOTHER user (for example the
    -- target of a credential reset), and that evaluation must not depend on the caller's state.
    and not (p_auth_user_id is not distinct from auth.uid() and admin.fn_session_must_change_password());
$function$;

create or replace function admin.fn_caller_organization_id()
returns bigint
language sql
stable
set search_path to 'admin', 'auth', 'pg_temp'
as $function$
  SELECT CASE WHEN admin.fn_session_must_change_password() THEN NULL ELSE COALESCE(
    (SELECT uc.active_organization_id FROM admin.user_context uc WHERE uc.auth_user_id = auth.uid()),
    (SELECT uo.organization_id FROM admin.user_organization uo
       WHERE uo.auth_user_id = auth.uid() AND uo.is_primary = true AND uo.status = true
       LIMIT 1)
  ) END
$function$;

create or replace function admin.fn_switch_organization(p_organization_id bigint)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_is_member boolean;
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  -- 280000: a session that must still change its temporary password may not change its active organization or application.
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_has_any_access := exists (select 1 from admin.user_organization where auth_user_id = auth.uid() and status = true)
    or exists (select 1 from admin.user_role where auth_user_id = auth.uid() and status = true);
  if not v_has_any_access then
    raise exception 'No active access was found for the current session.';
  end if;
  v_user_id := admin.fn_legacy_user_id_for(auth.uid());
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then
    raise exception 'Organization % is unknown.', p_organization_id;
  end if;
  if not admin.fn_is_organization_effectively_active(p_organization_id) then
    raise exception 'Your organization is inactive. Contact your organization administrator or platform support.';
  end if;

  if admin.fn_is_confirmed_administrator() then
    null;
  else
    select exists (
      select 1 from admin.user_organization
      where auth_user_id = auth.uid() and organization_id = p_organization_id and status = true
    ) into v_is_member;

    if not v_is_member then
      raise exception 'You are not a member of this organization.';
    end if;
  end if;

  -- ⚠️ Phase 1.1, D3: the ONLY place this function needs a legacy id. admin.user_context.user_id is that
  --    table's primary key and NOT NULL, and it is dual-written. Every authorization check above has
  --    already passed, so this is a data-shape requirement, not an authorization answer.
  if v_user_id is null then
    raise exception 'No legacy identity mapping (admin.app_user) exists for this login, and admin.user_context.user_id still requires one. Link this Auth account to an app user.';
  end if;

  insert into admin.user_context (user_id, auth_user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, auth.uid(), p_organization_id, null, now())
  on conflict (auth_user_id) do update
  set active_organization_id = excluded.active_organization_id,
      active_application_id = null,
      updated_at = now();
end;
$function$;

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
  v_has_any_access boolean;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  -- 280000: a session that must still change its temporary password may not change its active organization or application.
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_has_any_access := exists (select 1 from admin.user_organization where auth_user_id = auth.uid() and status = true)
    or exists (select 1 from admin.user_role where auth_user_id = auth.uid() and status = true);
  if not v_has_any_access then
    raise exception 'No active access was found for the current session.';
  end if;
  v_user_id := admin.fn_legacy_user_id_for(auth.uid());
  if p_application_id is null then
    raise exception 'An application is required.';
  end if;

  select active_organization_id into v_active_org_id from admin.user_context where auth_user_id = auth.uid();
  if v_active_org_id is null then
    raise exception 'No active organization. Switch organization before selecting an application.';
  end if;

  if not admin.fn_is_organization_effectively_active(v_active_org_id) then
    raise exception 'Your organization is inactive. Contact your organization administrator or platform support.';
  end if;

  if not admin.fn_effective_organization_application(
    v_active_org_id,
    p_application_id
  ) then
    raise exception 'Application % is not available to the active organization.', p_application_id;
  end if;

  select exists (
    select 1
    from admin.user_role ur
    join admin.organization_role orole
      on orole.organization_id = v_active_org_id and orole.role_id = ur.role_id and orole.status = true
    join admin.role_application ra
      on ra.role_id = ur.role_id and ra.application_id = p_application_id and ra.status = true
    where ur.auth_user_id = auth.uid() and ur.organization_id = v_active_org_id and ur.status = true
  ) into v_authorized;

  if admin.fn_is_confirmed_administrator() then
    v_authorized :=
      v_authorized
      or admin.fn_is_confirmed_administrator_in_org(v_active_org_id);

    if not v_authorized then
      raise exception 'Platform administrators use an application explicitly granted to them, or provisioned to the active organization.';
    end if;
  else
    if not v_authorized then
      raise exception 'You are not authorized to use this application in the active organization.';
    end if;
  end if;

  -- ⚠️ Phase 1.1, D3: the ONLY place this function needs a legacy id. admin.user_context.user_id is that
  --    table's primary key and NOT NULL, and it is dual-written. Every authorization check above has
  --    already passed, so this is a data-shape requirement, not an authorization answer.
  if v_user_id is null then
    raise exception 'No legacy identity mapping (admin.app_user) exists for this login, and admin.user_context.user_id still requires one. Link this Auth account to an app user.';
  end if;

  insert into admin.user_context (user_id, auth_user_id, active_organization_id, active_application_id, updated_at)
  values (v_user_id, auth.uid(), v_active_org_id, p_application_id, now())
  on conflict (auth_user_id) do update
  set active_application_id = excluded.active_application_id,
      updated_at = now();
end;
$function$;

-- ============================================================================================
-- PART C2: LAYER 3 -- five write-path guards, plus wfo.fn_update_my_profile_photo found in the same re-audit (the confirmed forced-password-change bypasses; see the note above PART 0's
-- second preflight block). Everything else about each function -- arguments, return type, search_path, existing authorization, grants --
-- is unchanged; only the guard, placed immediately after the caller is resolved and before any other check or side effect, is new.
-- ============================================================================================

-- admin.fn_update_own_profile: no explicit `auth.uid() is null` check existed (or is added here); an unauthenticated or
-- authenticated-without-an-app_user caller is unaffected, because fn_session_must_change_password() is false for them and they fall
-- through to the pre-existing "No active app user found" behaviour exactly as before.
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
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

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

-- admin.fn_set_organization_status: guard runs right after the caller (v_caller_id) is resolved, before the organization/status
-- validation, the impact read and the write. The pre-existing authorization trigger on admin.organization
-- (fn_protect_organization_hierarchy, untouched by this migration) still decides whether an unflagged caller may change THIS
-- organization's status.
CREATE OR REPLACE FUNCTION admin.fn_set_organization_status(
  p_organization_id bigint,
  p_status boolean,
  p_reason text DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = admin, pg_temp
AS $$
declare
  v_caller_id bigint;
  v_before jsonb;
  v_org admin.organization%rowtype;
  v_audit_id bigint;
begin
  v_caller_id := admin.fn_caller_user_id();
  if v_caller_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_organization_id is null or p_status is null then
    raise exception 'An organization and a status are required.';
  end if;

  -- Impact/preview, computed BEFORE the write (previous_status is what it says).
  v_before := admin.fn_organization_status_impact(p_organization_id);

  select * into v_org from admin.organization where organization_id = p_organization_id;
  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if (v_before ->> 'current_status')::boolean is not distinct from p_status then
    -- No-op: still audited, so a "Save Changes" that doesn't touch status never
    -- fires the trigger's authorization path unnecessarily, but an explicit
    -- Activate/Deactivate on a status that already matches is a no-op worth a
    -- clear answer rather than a silent success.
    return v_before || jsonb_build_object('changed', false, 'previous_status', v_org.status, 'new_status', p_status);
  end if;

  update admin.organization set status = p_status where organization_id = p_organization_id;

  insert into admin.organization_status_audit
    (organization_id, organization_code, organization_name, actor_user_id,
     previous_status, new_status, reason, descendant_count, affected_user_count)
  values
    (p_organization_id, v_org.organization_code, v_org.organization_name, v_caller_id,
     v_org.status, p_status, p_reason,
     coalesce((v_before ->> 'descendant_count')::int, 0),
     coalesce((v_before ->> 'affected_user_count')::int, 0))
  returning organization_status_audit_id into v_audit_id;

  return admin.fn_organization_status_impact(p_organization_id)
    || jsonb_build_object('changed', true, 'previous_status', v_org.status, 'new_status', p_status, 'audit_reference', v_audit_id);
end;
$$;

-- admin.fn_save_organization_application: ⚠️ SECURITY INVOKER, not DEFINER -- its own reads/writes on admin.organization_application
-- already run AS THE CALLING ROLE, so the RESTRICTIVE must_change_password_guard policy PART E below installs on this table already
-- covers it once this migration is live; this was a Layer-3 gap (no explicit call, so a flagged caller got a slower RLS failure instead
-- of the uniform 'must_change_password' hint), not a Layer-2 bypass. The guard is added anyway, for the same reason it is added to
-- functions RLS already covers elsewhere: a fast, explicit, uniform denial before any table is touched.
create or replace function admin.fn_save_organization_application(
  p_organization_application_id uuid,
  p_organization_id bigint,
  p_application_id bigint,
  p_status boolean,
  p_is_default boolean,
  p_provisioned_at timestamptz,
  p_launch_settings jsonb
)
returns setof admin.organization_application
language plpgsql
security invoker
set search_path = admin, pg_temp
as $$
declare
  v_id uuid;
  v_existing admin.organization_application%rowtype;
  v_default boolean := coalesce(p_is_default, false) and coalesce(p_status, true);
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if admin.fn_session_must_change_password() then raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password'; end if;
  if p_organization_id is null or p_application_id is null then raise exception 'Organization and application are required.'; end if;
  if not exists (select 1 from admin.organization where organization_id = p_organization_id) then raise exception 'Organization does not exist.'; end if;
  if not exists (select 1 from admin.application where application_id = p_application_id) then raise exception 'Application does not exist.'; end if;

  perform pg_advisory_xact_lock(p_organization_id);

  if p_organization_application_id is null then
    if exists (select 1 from admin.organization_application where organization_id = p_organization_id and application_id = p_application_id) then
      raise exception 'This organization already has that application.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and status = true and is_default = true;
    end if;
    insert into admin.organization_application
      (organization_id, application_id, status, provisioned_at, provisioned_by, is_default, launch_settings, created_by, updated_by)
    values
      (p_organization_id, p_application_id, coalesce(p_status, true), coalesce(p_provisioned_at, now()), auth.uid(), v_default, coalesce(p_launch_settings, '{}'::jsonb), auth.uid(), auth.uid())
    returning organization_application_id into v_id;
  else
    select * into v_existing from admin.organization_application where organization_application_id = p_organization_application_id for update;
    if not found then raise exception 'Organization application does not exist.'; end if;
    if v_existing.organization_id <> p_organization_id or v_existing.application_id <> p_application_id then
      raise exception 'Organization and application cannot be changed after provisioning.';
    end if;
    if v_default then
      update admin.organization_application
      set is_default = false, updated_at = now(), updated_by = auth.uid()
      where organization_id = p_organization_id and organization_application_id <> p_organization_application_id and status = true and is_default = true;
    end if;
    update admin.organization_application
    set status = coalesce(p_status, true), is_default = v_default,
        launch_settings = coalesce(p_launch_settings, launch_settings), updated_at = now(), updated_by = auth.uid()
    where organization_application_id = p_organization_application_id;
    v_id := p_organization_application_id;
  end if;

  return query select * from admin.organization_application where organization_application_id = v_id;
end;
$$;

-- admin.fn_onboard_organization: guard is new step "1A", right after the caller (v_actor_id) is resolved and before the login-identity,
-- duplicate, organization, membership, role and audit steps that follow.
CREATE OR REPLACE FUNCTION admin.fn_onboard_organization(p_parent_organization_id bigint, p_organization_code text, p_organization_name text, p_organization_type text DEFAULT 'OPERATING_ENTITY'::text, p_country_id bigint DEFAULT NULL::bigint, p_state_id bigint DEFAULT NULL::bigint, p_city_id bigint DEFAULT NULL::bigint, p_time_zone text DEFAULT NULL::text, p_currency_code text DEFAULT NULL::text, p_currency_symbol text DEFAULT NULL::text, p_application_ids bigint[] DEFAULT '{}'::bigint[], p_admin_auth_user_id uuid DEFAULT NULL::uuid, p_admin_email text DEFAULT NULL::text, p_admin_display_name text DEFAULT NULL::text, p_admin_first_name text DEFAULT NULL::text, p_admin_last_name text DEFAULT NULL::text, p_admin_phone text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
DECLARE
    v_actor_id        bigint;
    v_org             jsonb;
    v_new_org_id      bigint;
    v_org_admin_role  bigint;
    v_new_user_id     bigint;
    v_user_code       text;
    v_email           text := lower(btrim(coalesce(p_admin_email, '')));
    v_assigned        jsonb := '{}'::jsonb;
    v_audit_id        bigint;
    v_app_id          bigint;
BEGIN
    -- ══ 1. CALLER, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═══════════════
    v_actor_id := admin.fn_caller_user_id();
    IF v_actor_id IS NULL THEN
        RAISE EXCEPTION 'No active app user found for the current session.';
    END IF;

    -- ══ 1A. A SESSION THAT MUST STILL CHANGE ITS TEMPORARY PASSWORD MAY NOT ONBOARD AN ORGANIZATION ═══
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.' USING errcode = '42501', hint = 'must_change_password';
    END IF;

    -- ══ 2. THE LOGIN IDENTITY MUST ALREADY EXIST ═════════════════════════════
    IF p_admin_auth_user_id IS NULL THEN
        RAISE EXCEPTION 'A login identity is required. The Auth user must be created before this routine is called.';
    END IF;
    IF v_email = '' THEN
        RAISE EXCEPTION 'An administrator email address is required.';
    END IF;
    IF p_admin_display_name IS NULL OR btrim(p_admin_display_name) = '' THEN
        RAISE EXCEPTION 'An administrator display name is required.';
    END IF;

    -- ══ 3. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE lower(email) = v_email) THEN
        RAISE EXCEPTION 'An app user with the email % already exists.', v_email;
    END IF;
    IF EXISTS (SELECT 1 FROM admin.app_user WHERE auth_user_id = p_admin_auth_user_id) THEN
        RAISE EXCEPTION 'That login identity is already linked to an app user.';
    END IF;

    -- ══ 4. THE ORGANIZATION ═══════════════════════════════════════════════
    v_org := admin.fn_provision_organization(
        p_parent_organization_id, p_organization_code, p_organization_name, p_organization_type,
        p_country_id, p_state_id, p_city_id, p_time_zone, p_currency_code, p_currency_symbol,
        p_application_ids
    );
    v_new_org_id     := (v_org ->> 'organization_id')::bigint;
    v_org_admin_role := (v_org ->> 'org_admin_role_id')::bigint;

    IF v_new_org_id IS NULL THEN
        RAISE EXCEPTION 'Organization creation did not return an organization_id.';
    END IF;
    IF v_org_admin_role IS NULL THEN
        RAISE EXCEPTION 'The global ORG_ADMIN template is missing or inactive.';
    END IF;

    -- ══ 5. THE FIRST ORGANIZATION ADMINISTRATOR'S PROFILE ═══════════════════
    v_new_user_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
    v_user_code   := 'USR' || lpad(v_new_user_id::text, 6, '0');

    INSERT INTO admin.app_user (
        user_id, user_code, auth_user_id, organization_id,
        email, display_name, first_name, last_name, phone,
        status, account_state, created_by_user_id, activated_at
    ) VALUES (
        v_new_user_id, v_user_code, p_admin_auth_user_id, v_new_org_id,
        v_email, btrim(p_admin_display_name),
        nullif(btrim(coalesce(p_admin_first_name, '')), ''), nullif(btrim(coalesce(p_admin_last_name, '')), ''),
        nullif(btrim(coalesce(p_admin_phone, '')), ''),
        true, 'ACTIVE', v_actor_id, now()
    );

    -- ══ 6. MEMBERSHIP -- REQUIRED BEFORE fn_assign_access WILL DO ANYTHING ══
    -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED. This raw INSERT would have violated the new NOT NULL
    --    on admin.user_organization.auth_user_id and failed the whole onboarding transaction. The value is
    --    the same login written to app_user.auth_user_id in step 5 above -- both halves of the pair, from
    --    the same source, in the same statement group.
    INSERT INTO admin.user_organization (user_id, auth_user_id, organization_id, status, is_primary)
    VALUES (v_new_user_id, p_admin_auth_user_id, v_new_org_id, true, true);

    -- ══ 7. ORG_ADMIN, THROUGH THE EXISTING ROUTINE ═══════════════════════════
    v_assigned := admin.fn_assign_access(ARRAY[v_new_user_id], ARRAY[v_new_org_id], v_org_admin_role);

    -- ⚠️ 20260930220000: SECOND PASS OF THE SHARED PER-APPLICATION GRANT, NOW THAT ORG_ADMIN
    --    EXISTS. fn_provision_organization's own pass (step 4, inside itself) ran before this
    --    user existed and granted nothing to anyone -- calling the exact same routine again here,
    --    after the founding Organization Administrator is assigned, is what actually gets them
    --    MFIN_ADMIN/WFO_ADMIN/DRUTHIAI_ADMIN for whatever they requested at signup, immediately,
    --    in the same transaction. Same function, not a second implementation.
    IF p_application_ids IS NOT NULL AND array_length(p_application_ids, 1) IS NOT NULL THEN
        FOREACH v_app_id IN ARRAY p_application_ids LOOP
            PERFORM admin.fn_grant_application_admin_access_core(v_new_org_id, v_app_id);
        END LOOP;
    END IF;

    -- ══ 8. AUDIT ══════════════════════════════════════════════════════════
    INSERT INTO admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
    VALUES
        ('ASSIGN', v_actor_id, v_new_user_id, auth.uid(), p_admin_auth_user_id, v_new_org_id, v_org_admin_role,
         '{}', ARRAY[v_org_admin_role], coalesce((v_assigned ->> 'rows_created')::int, 0))
    RETURNING access_change_audit_id INTO v_audit_id;

    RETURN v_org || jsonb_build_object(
        'admin_user_id',   v_new_user_id,
        'admin_user_code', v_user_code,
        'admin_role_id',   v_org_admin_role,
        'access',          v_assigned,
        'audit_reference', v_audit_id
    );
END;
$function$;

-- admin.fn_complete_organization_onboarding: guard runs right after the `v_caller_auth_id is null` check, before the app_user lookup,
-- the "already belongs to an organization" check, every validation, and the tenant-organization creation.
CREATE OR REPLACE FUNCTION admin.fn_complete_organization_onboarding(p_organization_code text, p_organization_name text, p_organization_type text, p_country_id bigint, p_state_id bigint, p_city_id bigint, p_time_zone text, p_currency_code text, p_currency_symbol text, p_application_ids bigint[])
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
  --    role INSERT with "Application % is not provisioned to organization %." — the
  --    trigger was correct and onboarding was writing in the wrong order.
  --
  --    ⚠️ THE TRIGGER IS NOT WEAKENED, DEFERRED OR BYPASSED, AND MUST NOT BE. It is a
  --       real invariant: a role may not grant access to an application the
  --       organization does not hold. The write order moved to satisfy it.
  --
  --    This is the SAME statement, relocated — not a second provisioning path. There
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

-- wfo.fn_update_my_profile_photo: structurally identical to admin.fn_update_own_profile above -- a self-service write via
-- admin.fn_caller_user_id(), found in the same re-audit that added this function to PART C2. Guard runs right after the caller is
-- resolved, before the UPDATE.
create or replace function wfo.fn_update_my_profile_photo(p_path text, p_updated_at timestamptz default now())
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_updated integer;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  update wfo.wfo_employee
  set profile_image_path = p_path,
      profile_image_updated_at = p_updated_at,
      updated_by = v_user_id,
      updated_at = now()
  where app_user_id = v_user_id;

  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'No employee record is linked to the current session.';
  end if;
end;
$function$;

-- admin.fn_end_impersonation_session: DELIBERATELY LEFT UNGUARDED. Ending an impersonation session you started is a de-escalation, not a
-- privileged write on someone else's behalf -- it can only end a session this same caller (v_initiator_id, resolved from auth.uid(), never
-- an argument) already started, and touches nothing but that row's end_time/outcome. Refusing it to a flagged administrator would leave an
-- impersonation session open with no way to close it except waiting for its own timeout, which is a worse security position than letting a
-- flagged administrator end what they started. Its existing authorization (initiator match, session must still be open) is unchanged.
--
-- ============================================================================================
-- PART D: EXPLICIT REVOKE / GRANT
-- ============================================================================================
-- The rule is called from policy expressions (evaluated as the request role) and from fn_caller_organization_id (an invoker's-rights
-- function), so every request role needs EXECUTE. It reveals only the caller's own flag.
revoke all on function admin.fn_session_must_change_password() from public, anon, authenticated, service_role;
revoke all on function admin.fn_pre_request_guard()            from public, anon, authenticated, service_role;
grant  execute on function admin.fn_session_must_change_password() to anon, authenticated, service_role, postgres;
grant  execute on function admin.fn_pre_request_guard()            to anon, authenticated, service_role, postgres;
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'authenticator') then
    execute 'grant execute on function admin.fn_session_must_change_password() to authenticator';
    execute 'grant execute on function admin.fn_pre_request_guard() to authenticator';
  end if;
end $$;

-- ============================================================================================
-- PART E: LAYER 2 -- the restrictive row-level-security policy, on every RLS-enabled table
-- ============================================================================================
-- `(select ...)` makes the rule an InitPlan: evaluated once per statement, not once per row.
do $$
declare
  r record;
  v_count integer := 0;
begin
  for r in
    select n.nspname as s, c.relname as t
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname in ('admin', 'wfo', 'mfin') and c.relkind in ('r', 'p') and c.relrowsecurity
  loop
    execute format('drop policy if exists must_change_password_guard on %I.%I', r.s, r.t);
    execute format(
      'create policy must_change_password_guard on %I.%I as restrictive for all to authenticated
         using ((select admin.fn_session_must_change_password()) is not true)
         with check ((select admin.fn_session_must_change_password()) is not true)', r.s, r.t);
    v_count := v_count + 1;
  end loop;
  raise notice '20260930280000: must_change_password_guard applied to % row-security-enabled tables in admin/wfo/mfin.', v_count;

  -- Storage: the profile-photo and document buckets are reachable through the Storage API, which does not go through PostgREST.
  if to_regclass('storage.objects') is not null then
    execute 'drop policy if exists must_change_password_guard on storage.objects';
    execute 'create policy must_change_password_guard on storage.objects as restrictive for all to authenticated
               using ((select admin.fn_session_must_change_password()) is not true)
               with check ((select admin.fn_session_must_change_password()) is not true)';
  end if;
end $$;

-- ============================================================================================
-- PART F: LAYER 1 -- activate the hook
-- ============================================================================================
do $$
begin
  execute 'alter role authenticator set pgrst.db_pre_request = ''admin.fn_pre_request_guard''';
end $$;

-- ============================================================================================
-- PART G: POST-CONDITIONS
-- ============================================================================================
do $$
declare
  v_fn text;
  v_policies integer;
  v_cfg text;
begin
  foreach v_fn in array array['admin.fn_session_must_change_password()', 'admin.fn_pre_request_guard()'] loop
    if has_function_privilege('public', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: PUBLIC can EXECUTE %.', v_fn;
    end if;
    if not (has_function_privilege('anon', v_fn::regprocedure, 'EXECUTE') and has_function_privilege('authenticated', v_fn::regprocedure, 'EXECUTE')
            and has_function_privilege('service_role', v_fn::regprocedure, 'EXECUTE')) then
      raise exception 'Post-condition failed: % must be executable by anon, authenticated and service_role (PostgREST calls it as the request role).', v_fn;
    end if;
  end loop;
  select count(*) into v_policies from pg_policies p
   where p.policyname = 'must_change_password_guard' and p.schemaname in ('admin', 'wfo', 'mfin');
  if v_policies = 0 then
    raise exception 'Post-condition failed: no must_change_password_guard policy exists.';
  end if;
  select c into v_cfg
    from pg_roles r, unnest(coalesce(r.rolconfig, '{}'::text[])) c
   where r.rolname = 'authenticator' and c like 'pgrst.db_pre_request=%'
   limit 1;
  if v_cfg is distinct from 'pgrst.db_pre_request=admin.fn_pre_request_guard' then
    raise exception 'Post-condition failed: authenticator pre-request hook is %, expected admin.fn_pre_request_guard.', coalesce(v_cfg, '<unset>');
  end if;
  if to_regclass('storage.objects') is not null and not exists (
    select 1 from pg_policies p
     where p.schemaname = 'storage' and p.tablename = 'objects' and p.policyname = 'must_change_password_guard'
  ) then
    raise exception 'Post-condition failed: storage.objects does not have must_change_password_guard.';
  end if;
  if position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_effective_interface_privileges(uuid,bigint)'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_caller_organization_id()'::regprocedure)) = 0 then
    raise exception 'Post-condition failed: the RBAC engine does not call the guard.';
  end if;
  if position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_switch_organization(bigint)'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_switch_application(bigint)'::regprocedure)) = 0 then
    raise exception 'Post-condition failed: the switch routines do not call the guard.';
  end if;
  -- Run as the migration role with no request claims: the hook must simply return.
  perform admin.fn_pre_request_guard();
  if admin.fn_session_must_change_password() is distinct from false then
    raise exception 'Post-condition failed: a request with no claims must not be treated as flagged.';
  end if;

  -- PART C2's six: source calls the rule, and each still matches the exact guarded body this migration wrote.
  if position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_update_own_profile(text,text,text,text,timestamptz)'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_set_organization_status(bigint,boolean,text)'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'::regprocedure)) = 0
     or position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'wfo.fn_update_my_profile_photo(text,timestamptz)'::regprocedure)) = 0 then
    raise exception 'Post-condition failed: one of the six PART C2 functions does not call the guard.';
  end if;
  if md5(replace((select p.prosrc from pg_proc p where p.oid = 'admin.fn_update_own_profile(text,text,text,text,timestamptz)'::regprocedure), E'\r', '')) <> '351657518c96947a49b433a17e740ef9'
     or md5(replace((select p.prosrc from pg_proc p where p.oid = 'admin.fn_set_organization_status(bigint,boolean,text)'::regprocedure), E'\r', '')) <> '9db48ab84095651a4f36e1cd378ecf15'
     or md5(replace((select p.prosrc from pg_proc p where p.oid = 'admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)'::regprocedure), E'\r', '')) <> '25b4bbec522e5e9525f9fa6c57ab0b27'
     or md5(replace((select p.prosrc from pg_proc p where p.oid = 'admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)'::regprocedure), E'\r', '')) <> 'a9c40e0caa7930950ad081be6a55b6ce'
     or md5(replace((select p.prosrc from pg_proc p where p.oid = 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])'::regprocedure), E'\r', '')) <> '52d534336b54a9981b7bce6016d9b57a'
     or md5(replace((select p.prosrc from pg_proc p where p.oid = 'wfo.fn_update_my_profile_photo(text,timestamptz)'::regprocedure), E'\r', '')) <> '711b88233dda30a1df74906bec8a5d82' then
    raise exception 'Post-condition failed: one of the six PART C2 functions does not match its expected guarded body.';
  end if;
  -- CREATE OR REPLACE does not alter an existing function's ACL; this only catches a future edit to this file that adds a stray REVOKE/GRANT.
  if not has_function_privilege('authenticated', 'admin.fn_update_own_profile(text,text,text,text,timestamptz)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'admin.fn_set_organization_status(bigint,boolean,text)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'admin.fn_save_organization_application(uuid,bigint,bigint,boolean,boolean,timestamptz,jsonb)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'admin.fn_onboard_organization(bigint,text,text,text,bigint,bigint,bigint,text,text,text,bigint[],uuid,text,text,text,text,text)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'admin.fn_complete_organization_onboarding(text,text,text,bigint,bigint,bigint,text,text,text,bigint[])', 'EXECUTE')
     or not has_function_privilege('authenticated', 'wfo.fn_update_my_profile_photo(text,timestamptz)', 'EXECUTE') then
    raise exception 'Post-condition failed: `authenticated` lost EXECUTE on one of the six PART C2 functions.';
  end if;
  if position('fn_session_must_change_password' in (select p.prosrc from pg_proc p where p.oid = 'admin.fn_end_impersonation_session(uuid,text)'::regprocedure)) <> 0 then
    raise exception 'Post-condition failed: admin.fn_end_impersonation_session must stay unguarded (deliberate exception; see PART C2 comment).';
  end if;
end $$;

commit;

-- The hook is read by PostgREST at start-up or on this notification.
notify pgrst, 'reload config';

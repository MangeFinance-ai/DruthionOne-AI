-- Druthion One — fix: a parent organization's ORG_ADMIN cannot create a child organization's
-- first administrator. Forward-only. Rollback:
-- supabase/rollbacks/20261021090000_fix_child_organization_admin_bootstrap_rollback.sql
--
-- ⚠️ REVISION 2, 2026-10-21. The first version of this file applied cleanly but failed live on
--    the very next attempt with {"detail":"Invalid user role assignment."} — a SECOND, separate
--    bug, in my own fix, not a pre-existing one. admin.user_role is interface-granular (one row
--    per auth_user_id/role_id/organization_id/application_id/module_id/interface_id, not one row
--    per user+role+org), and admin.fn_validate_user_role_assignment's trigger enforces that
--    shape via admin.fn_is_valid_user_role_assignment on every insert into admin.user_role,
--    regardless of which function performs it. The first version's INSERT supplied only four
--    columns, leaving application_id/module_id/interface_id NULL, which the trigger correctly
--    rejected. PART 1's INSERT below now mirrors fn_assign_access's own (20261007140000) exact
--    per-interface row generation instead of a naive single row — see the comment at the INSERT
--    itself for the full join shape and why each join exists.
--
-- ============================================================================
-- CONFIRMED ROOT CAUSE (live, via Edge Function logs, 2026-10-21)
-- ============================================================================
-- admin.fn_complete_organization_setup (the Create Organization wizard's one RPC) creates the
-- child organization, then calls admin.fn_assign_access(array[v_auth], array[v_org], v_role) to
-- grant its first administrator the global ORG_ADMIN template role. For a brand-new organization
-- (zero role holders), fn_assign_access can only authorize that grant one way:
--
--   admin.fn_is_confirmed_administrator() AND admin.fn_organization_has_no_role_holders(v_org_id)
--
-- fn_is_confirmed_administrator() requires the literal global role_code = 'ADMIN', held with
-- organization_id IS NULL, at the platform provider organization (fn_global_admin_principal). An
-- organization administrator who holds a scoped admin role (e.g. DTS_CORE_ADMIN) instead of the
-- platform-global ADMIN role fails this -- even though admin.fn_can_create_organization(parent),
-- the SAME oracle that already authorized the organization's creation two statements earlier,
-- says they are entitled to create exactly this child. Confirmed live:
--   {"detail":"You do not have permission to assign access in organization 206."}
-- across every attempt, regardless of which applications were selected (the DRUTHI entitlement
-- gap from an earlier attempt was a red herring -- a different, already-resolved failure from an
-- earlier point in the same debugging session).
--
-- ============================================================================
-- WHAT THIS FILE DOES, AND WHY IT IS SAFE
-- ============================================================================
-- admin.fn_assign_access is NOT MODIFIED AT ALL. Every existing authorization path for ordinary
-- role assignment is untouched -- global ADMIN stays reserved for platform administrators,
-- DTS_CORE_ADMIN is never treated as a global ADMIN, and nothing here widens
-- fn_is_confirmed_administrator or fn_global_admin_principal.
--
-- Instead, PART 1 adds ONE new function, admin.fn_bootstrap_child_org_admin, with properties that
-- make it safe to exist without weakening anything:
--   - SECURITY DEFINER, owned by the same role as every other admin.fn_* function here.
--   - REVOKE ALL ... FROM PUBLIC, anon, authenticated -- NO CLIENT CAN EVER CALL THIS DIRECTLY.
--     A Postgres function owner may call its own SECURITY DEFINER functions without a separate
--     EXECUTE grant, so fn_complete_organization_setup can still call it internally; PostgREST,
--     and therefore every browser and every forged RPC request, cannot reach it at all. This is
--     what makes the authorization "tied to the specific organization-creation operation" rather
--     than a standing, generally-callable bootstrap path -- there is no RPC surface to call later,
--     on an unrelated empty organization, no matter who is asking.
--   - Re-derives the caller from auth.uid() (never a parameter) and re-asks
--     admin.fn_can_create_organization(parent of the target organization) -- the EXACT oracle
--     fn_complete_organization_setup already used to authorize creating this organization in the
--     first place. Nothing here invents a new notion of "who may do this."
--   - Grants ONLY the global ORG_ADMIN template role (role_code = 'ORG_ADMIN',
--     organization_id IS NULL), and only scoped to the target child organization_id -- never
--     organization_id IS NULL, never any other role_code, never ADMIN.
--   - Refuses (does not silently no-op) if the caller is not authorized to create under the
--     target organization's real parent, or if the role requested is anything other than the
--     ORG_ADMIN or EMPLOYEE templates (REVISION 3 -- see below).
--
-- PART 2 re-creates admin.fn_complete_organization_setup identically to its live
-- (20261007190000) body, with exactly TWO lines changed: both of its fn_assign_access calls --
-- the ORG_ADMIN grant and the administrator's own Workforce EMPLOYEE persona grant right after it
-- -- now call fn_bootstrap_child_org_admin instead. Every other line, including the comments, is
-- unchanged.
--
-- ⚠️ REVISION 3, 2026-10-21. Confirmed live: ORG_ADMIN now grants successfully (organization_id
--    advanced from 206 through 218 across retries, each one reaching further into the function
--    before failing). The NEXT failure was fn_complete_organization_setup's SECOND
--    fn_assign_access call -- the administrator's EMPLOYEE persona, granted immediately after
--    ORG_ADMIN -- with the IDENTICAL "You do not have permission to assign access" text, because
--    it was still calling fn_assign_access directly. Two changes close this:
--      1. fn_bootstrap_child_org_admin now accepts role_code IN ('ORG_ADMIN', 'EMPLOYEE'), not
--         ORG_ADMIN alone -- the exact two roles this one bootstrap operation grants, nothing more.
--      2. Its admin.fn_organization_has_no_role_holders(...) gate is REMOVED. That gate was
--         correct for the FIRST grant (truly zero role holders) but wrong for the SECOND: by the
--         time EMPLOYEE is granted, ORG_ADMIN already exists, so the organization is no longer
--         role-holder-free and the gate would refuse a second, equally legitimate grant from the
--         same trusted call site. The real security boundary was never this gate -- it is the
--         absent EXECUTE grant (still absent, still checked by the postcheck below) plus
--         fn_can_create_organization, both unconditional on which role is being granted.
--         Duplicate-row protection remains, per (target user, role, interface), via the INSERT's
--         own NOT EXISTS guard.
--
-- ⚠️ RESOLVED, 2026-10-21: fn_assign_access's SECOND check (the role must be explicitly enabled
--    for the organization via admin.organization_role, unless it is the global ADMIN role) is
--    ALREADY SATISFIED before fn_bootstrap_child_org_admin is ever reached for ORG_ADMIN --
--    traced, not assumed. Section "══ 4. ENABLE THE ORG_ADMIN TEMPLATE FOR THE NEW ORGANIZATION
--    ══" inside admin.fn_provision_organization (live, 20260930220000) unconditionally inserts
--    the (organization_id, ORG_ADMIN role_id) row for every newly created organization, with no
--    caller-identity check of its own. EMPLOYEE's own organization_role row is inserted by
--    fn_complete_organization_setup itself, immediately before the EMPLOYEE grant call (unchanged,
--    see "5b. THE EMPLOYEE PERSONA" below) -- so this is satisfied for both calls by the time
--    either reaches fn_bootstrap_child_org_admin.
--
-- ⚠️ CONCURRENCY: fn_bootstrap_child_org_admin takes a transaction-scoped advisory lock (keyed by
--    organization_id, its own namespace) before its insert, mirroring 20260930351000's fix for the
--    identical race in fn_assign_access itself (confirmed live there as the actual cause of a
--    duplicate Kashi Co. Organization Administrator row). Advisory locks are re-entrant within one
--    transaction, so acquiring the same lock twice (once per role, in this function's two calls
--    per organization) is safe and not a self-deadlock.

begin;

do $preflight$
begin
  if to_regprocedure('admin.fn_complete_organization_setup(jsonb)') is null then
    raise exception 'admin.fn_complete_organization_setup is not installed. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_can_create_organization(bigint)') is null then
    raise exception 'admin.fn_can_create_organization is not installed. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_organization_has_no_role_holders(bigint)') is null then
    raise exception 'admin.fn_organization_has_no_role_holders is not installed. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.role where role_code = 'ORG_ADMIN' and organization_id is null and status = true) then
    raise exception 'The global ORG_ADMIN template role is missing or inactive. Nothing was changed.';
  end if;
end $preflight$;

-- ============================================================================
-- PART 1 — admin.fn_bootstrap_child_org_admin. No GRANT EXECUTE to any client role, anywhere
-- in this file -- that omission is deliberate and is the function's actual security boundary.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_bootstrap_child_org_admin(
  p_organization_id bigint,
  p_target_auth_user_id uuid,
  p_role_id bigint
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller  uuid := auth.uid();
  v_parent  bigint;
  v_created boolean := false;
  v_rows    integer := 0;
begin
  if v_caller is null or not admin.fn_auth_user_is_active(v_caller) then
    raise exception 'No active account was found for the current session.';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;

  select o.parent_organization_id into v_parent
  from admin.organization o
  where o.organization_id = p_organization_id and o.status = true;
  if v_parent is null then
    raise exception 'Organization % is unknown, inactive, or has no parent (tenant roots are bootstrapped by a confirmed administrator, not this path).', p_organization_id;
  end if;

  -- ⚠️ THE ONE AUTHORIZATION QUESTION THIS ASKS, AND IT IS NOT A NEW ONE: the same oracle
  --    fn_complete_organization_setup already used to authorize creating this organization,
  --    re-asked here against its real parent. Nothing here decides "who may do this" on its own.
  if not admin.fn_can_create_organization(v_parent) then
    raise exception 'You are not authorized to provision the first administrator of organization %.', p_organization_id using errcode = '42501';
  end if;

  -- ⚠️ TRANSACTION-SCOPED ADVISORY LOCK, SAME PATTERN AS 20260930351000's FIX FOR
  --    fn_assign_access's OWN check-then-insert race (confirmed live there: "exactly what
  --    happened for Kashi Co.'s Organization Administrator" -- two concurrent callers both
  --    passing a duplicate-row guard before either write commits). A distinct namespace string so
  --    this cannot collide with fn_assign_access's own lock domain. Keyed by organization_id
  --    alone, and safe to acquire twice in the same transaction (this function is now called
  --    twice per organization -- see below) since Postgres advisory locks are re-entrant within
  --    one transaction.
  perform pg_advisory_xact_lock(
    hashtext('admin.fn_bootstrap_child_org_admin:organization_id'),
    hashtext(p_organization_id::text)
  );

  -- ⚠️ REMOVED, 2026-10-21 (second live failure: "You do not have permission to assign access",
  --    at fn_complete_organization_setup's SECOND fn_assign_access call -- the administrator's
  --    own Workforce EMPLOYEE persona, granted immediately after ORG_ADMIN succeeds). This used
  --    to require admin.fn_organization_has_no_role_holders(p_organization_id), which was correct
  --    for the FIRST grant (the organization truly has none yet) but wrong for the SECOND: by the
  --    time EMPLOYEE is granted, ORG_ADMIN already exists, so the organization is no longer
  --    role-holder-free, and this gate would refuse a second, equally legitimate grant performed
  --    by the same trusted call site. The real security boundary was never this gate -- it is the
  --    EXECUTE grant this function still does not have (see this file's header) plus
  --    fn_can_create_organization, both unconditional. Duplicate-row protection is still enforced,
  --    per (target user, role, interface), by the INSERT's own NOT EXISTS guard below.
  --
  -- ⚠️ WIDENED, SAME DATE: role_code = 'ORG_ADMIN' ONLY becomes ORG_ADMIN OR EMPLOYEE -- the exact
  --    two role grants fn_complete_organization_setup performs during its own bootstrap, and
  --    nothing else. Both are global templates (organization_id IS NULL); neither is ADMIN.
  if not exists (
    select 1 from admin.role r
    where r.role_id = p_role_id and r.role_code in ('ORG_ADMIN', 'EMPLOYEE') and r.organization_id is null and r.status = true
  ) then
    raise exception 'Only the global ORG_ADMIN or EMPLOYEE template role may be granted through this bootstrap path.';
  end if;

  if not admin.fn_auth_account_usable(p_target_auth_user_id) then
    raise exception 'The target administrator account is invalid or inactive.';
  end if;

  -- ⚠️ CORRECTED, 2026-10-21 (first apply failed live with "Invalid user role assignment.").
  --    admin.user_role IS INTERFACE-GRANULAR -- one row per (auth_user_id, role_id,
  --    organization_id, application_id, module_id, interface_id), not one row per (user, role,
  --    org). A row missing application_id/module_id/interface_id fails
  --    admin.fn_is_valid_user_role_assignment's NOT NULL checks, which
  --    admin.fn_validate_user_role_assignment's trigger enforces on every insert into
  --    admin.user_role regardless of which function performs it -- confirmed live, this is
  --    exactly what the first version of this function hit. This INSERT now mirrors
  --    fn_assign_access's own (20261007140000) row-generation exactly: one row per interface the
  --    role's role_interface_privilege grants, joined through application_interface /
  --    application_module / application (all active) and organization_application (provisioned
  --    to this organization) and role_application (the role authorized for that application),
  --    with the same fn_is_valid_user_role_assignment re-check and NOT EXISTS duplicate guard
  --    fn_assign_access itself uses. Nothing here is a new policy -- it is the existing one,
  --    copied rather than re-derived, for exactly the reason every other function in this
  --    migration reuses an existing oracle instead of inventing a parallel rule.
  insert into admin.user_role (
    auth_user_id, role_id, organization_id, application_id, module_id, interface_id,
    status, assigned_by_auth_user_id
  )
  select distinct
    p_target_auth_user_id, p_role_id, p_organization_id, ai.application_id, ai.module_id, ai.interface_id,
    true, v_caller
  from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status = true
  join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status = true
  join admin.application a on a.application_id = ai.application_id and a.status = true
  join admin.organization_application oa on oa.organization_id = p_organization_id and oa.application_id = ai.application_id and oa.status = true
  join admin.role_application ra on ra.role_id = p_role_id and ra.application_id = ai.application_id and ra.status = true
  where rip.role_id = p_role_id and rip.status = true and rip.effect = 'ALLOW'
    and admin.fn_is_valid_user_role_assignment(p_target_auth_user_id, p_role_id, p_organization_id, ai.application_id, ai.module_id, ai.interface_id)
    and not exists (
      select 1 from admin.user_role existing
      where existing.auth_user_id = p_target_auth_user_id and existing.organization_id = p_organization_id
        and existing.role_id = p_role_id and existing.interface_id = ai.interface_id and existing.status = true
    );

  get diagnostics v_rows = row_count;
  v_created := v_rows > 0;

  return jsonb_build_object('rows_created', v_rows);
end;
$function$;

REVOKE ALL ON FUNCTION admin.fn_bootstrap_child_org_admin(bigint, uuid, bigint) FROM PUBLIC, anon, authenticated;

-- ============================================================================
-- PART 2 — admin.fn_complete_organization_setup, identical to its live (20261007190000) body
-- except the ORG_ADMIN grant now calls fn_bootstrap_child_org_admin instead of fn_assign_access.
-- Every comment, variable and other statement is unchanged.
-- ============================================================================
CREATE OR REPLACE FUNCTION admin.fn_complete_organization_setup(p_payload jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller     uuid := auth.uid();
  v_org_json   jsonb := p_payload -> 'organization';
  v_admin      jsonb := p_payload -> 'admin';
  v_employee   jsonb := p_payload -> 'admin' -> 'employee';
  v_parent     bigint := nullif(p_payload -> 'organization' ->> 'parent_organization_id', '')::bigint;
  v_provider   bigint := admin.fn_provider_organization_id();
  v_code       text := upper(btrim(coalesce(p_payload -> 'organization' ->> 'code', '')));
  v_auth       uuid := nullif(p_payload -> 'admin' ->> 'auth_user_id', '')::uuid;
  v_login      text := lower(btrim(coalesce(p_payload -> 'admin' ->> 'login_email', '')));
  v_root_app   bigint;
  v_apps       bigint[];
  v_app        bigint;
  v_org        bigint;
  v_resumed    boolean := false;
  v_created    jsonb;
  v_role       bigint;
  v_assign     jsonb;
  v_rows       integer;
  v_emp        uuid;
  v_emp_number text;
  v_apps_out   jsonb;
  v_persona    bigint;
begin
  if v_caller is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_auth_user_is_active(v_caller) then
    raise exception 'No active account was found for the current session.';
  end if;
  if not admin.fn_can_create_organization(v_parent) then
    raise exception 'You are not authorized to create an organization under that parent.' using errcode = '42501';
  end if;
  if v_code = '' or coalesce(btrim(v_org_json ->> 'name'), '') = '' then
    raise exception 'Organization code and name are required.' using errcode = '23514';
  end if;
  if v_auth is null or v_login = '' or coalesce(btrim(v_admin ->> 'display_name'), '') = '' then
    raise exception 'The administrator''s login identity, login email and display name are required.' using errcode = '23514';
  end if;
  if v_employee is null then
    raise exception 'The administrator''s employee details are required.' using errcode = '23514';
  end if;
  select a.application_id into v_root_app from admin.application a where a.application_code = 'ROOT' and a.status = true;
  if v_root_app is null then
    raise exception 'The Administration Hub application is missing or inactive.';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into v_apps
  from (
    select (jsonb_array_elements_text(coalesce(p_payload -> 'application_ids', '[]'::jsonb)))::bigint as x
    union
    select v_root_app
  ) t;
  if exists (select 1 from unnest(v_apps) a(id) where not exists (select 1 from admin.application ap where ap.application_id = a.id and ap.status = true)) then
    raise exception 'One or more selected applications are unknown or inactive.' using errcode = '23514';
  end if;
  if not exists (select 1 from auth.users u where u.id = v_auth and lower(u.email) = v_login and u.deleted_at is null) then
    raise exception 'The administrator''s login identity does not match the login email.';
  end if;
  select o.organization_id into v_org from admin.organization o where o.organization_code = v_code;
  if v_org is not null then
    if (select o.parent_organization_id from admin.organization o where o.organization_id = v_org) is distinct from coalesce(v_parent, v_provider)
       or not exists (
         select 1 from admin.user_role ur
         join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
         where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
       ) then
      raise exception 'Organization code % is already in use.', v_code;
    end if;
    v_resumed := true;
    foreach v_app in array v_apps loop
      perform admin.fn_ensure_organization_application(v_org, v_app);
    end loop;
  else
    if exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_auth) or exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_auth) then
      raise exception 'That login identity is already in use.' using errcode = '23505';
    end if;
    v_created := admin.fn_provision_organization(
      v_parent, v_code, btrim(v_org_json ->> 'name'),
      coalesce(nullif(btrim(v_org_json ->> 'type'), ''), 'OPERATING_ENTITY'),
      nullif(v_org_json ->> 'country_id', '')::bigint, nullif(v_org_json ->> 'state_id', '')::bigint,
      nullif(v_org_json ->> 'city_id', '')::bigint, nullif(btrim(coalesce(v_org_json ->> 'time_zone', '')), ''),
      nullif(btrim(coalesce(v_org_json ->> 'currency_code', '')), ''), nullif(btrim(coalesce(v_org_json ->> 'currency_symbol', '')), ''),
      v_apps
    );
    v_org := (v_created ->> 'organization_id')::bigint;
    if v_org is null then
      raise exception 'Organization creation did not return an organization_id.';
    end if;
  end if;
  insert into admin.user_organization (auth_user_id, organization_id, is_primary, status) values (v_auth, v_org, true, true)
  on conflict (organization_id, auth_user_id) do update set status = true;
  select r.role_id into v_role from admin.role r where r.role_code = 'ORG_ADMIN' and r.organization_id is null and r.status = true;
  if v_role is null then
    raise exception 'The global ORG_ADMIN template is missing or inactive.';
  end if;
  -- ⚠️ CHANGED, 2026-10-21. Was: admin.fn_assign_access(array[v_auth], array[v_org], v_role).
  --    fn_assign_access's own authorization cannot grant a brand-new organization's FIRST
  --    ORG_ADMIN unless the caller holds the platform-global ADMIN role -- see this migration's
  --    header. fn_bootstrap_child_org_admin re-asks the same fn_can_create_organization(v_parent)
  --    question fn_complete_organization_setup already answered above, and has no client-facing
  --    EXECUTE grant at all (see PART 1), so this is not a widened authorization surface.
  v_assign := admin.fn_bootstrap_child_org_admin(v_org, v_auth, v_role);
  v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
  if v_rows > 0 then
    insert into admin.access_change_audit
      (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
       previous_role_ids, resulting_role_ids, rows_created)
    values ('ASSIGN', v_caller, v_auth, v_org, v_role, '{}', array[v_role], v_rows);
  end if;
  if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_role and ur.status = true) then
    raise exception 'The Organization Administrator role could not be granted.';
  end if;
  foreach v_app in array v_apps loop
    perform admin.fn_grant_application_admin_access_core(v_org, v_app);
  end loop;
  v_emp := wfo.fn_create_employee_record(
    v_org, v_auth,
    v_employee || jsonb_build_object('work_email', coalesce(nullif(btrim(v_employee ->> 'work_email'), ''), v_login))
  );
  select e.employee_number into v_emp_number from wfo.wfo_employee e where e.employee_id = v_emp;

  -- 5b. THE EMPLOYEE PERSONA: the administrator is also an employee. When Workforce Ops is effectively provisioned to the new organization they hold the least-privilege
  --     EMPLOYEE role in addition to their administrator roles; EMPLOYEE is enabled for the organization here (the tenant's own opt-in made at setup, like a default
  --     administrator role) and materialized through the same assignment routine (which refuses a role that grants nothing).
  select r.role_id into v_persona
  from admin.role r join admin.role_application ra on ra.role_id = r.role_id and ra.status
  join admin.application a on a.application_id = ra.application_id and a.application_code = 'WFO' and a.status
  where r.role_code = 'EMPLOYEE' and r.organization_id is null and r.status and r.org_assignable
    and admin.fn_effective_organization_application(v_org, a.application_id);
  if v_persona is not null then
    insert into admin.organization_role (organization_id, role_id, status)
    select v_org, v_persona, true where not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_persona);
    if exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_persona and oro.status) then
      -- ⚠️ CHANGED, 2026-10-21 (second live failure). Was: admin.fn_assign_access(array[v_auth],
      --    array[v_org], v_persona) -- fails here for the exact same reason it failed on the
      --    ORG_ADMIN grant above: the caller doesn't hold platform-global ADMIN, and by this
      --    point the organization already has a role holder (ORG_ADMIN) so even
      --    fn_assign_access's own bootstrap branch no longer applies. fn_bootstrap_child_org_admin
      --    now accepts EMPLOYEE as well as ORG_ADMIN -- see PART 1 -- for exactly this call site.
      v_assign := admin.fn_bootstrap_child_org_admin(v_org, v_auth, v_persona);
      v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
      if v_rows > 0 then
        insert into admin.access_change_audit (action, actor_auth_user_id, target_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
        values ('ASSIGN', v_caller, v_auth, v_org, v_persona, '{}', array[v_persona], v_rows);
      end if;
      if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_persona and ur.status = true) then
        raise exception 'The Employee role could not be granted to the administrator.';
      end if;
    end if;
  end if;
  select coalesce(jsonb_agg(jsonb_build_object(
           'application_id', a.application_id, 'application_code', a.application_code,
           'application_name', a.application_name, 'route', a.route,
           'admin_role_code', a.default_admin_role_code,
           'admin_role_granted', case when a.default_admin_role_code is null then null else exists (
              select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id
              where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
                and r.role_code = a.default_admin_role_code and r.organization_id is null) end
         ) order by a.display_order, a.application_id), '[]'::jsonb)
    into v_apps_out
  from admin.application a
  where a.application_id = any (v_apps);
  if exists (select 1 from jsonb_array_elements(v_apps_out) e where e ->> 'admin_role_granted' = 'false') then
    raise exception 'The administrator role for one or more selected applications could not be granted.';
  end if;
  return jsonb_build_object(
    'organization_id', v_org,
    'organization_code', v_code,
    'organization_name', (select o.organization_name from admin.organization o where o.organization_id = v_org),
    'parent_organization_id', (select o.parent_organization_id from admin.organization o where o.organization_id = v_org),
    'employee_id', v_emp,
    'employee_number', v_emp_number,
    'org_admin_role_id', v_role,
    'applications', v_apps_out,
    'resumed', v_resumed
  );
end;
$function$;

do $postcheck$
begin
  if to_regprocedure('admin.fn_bootstrap_child_org_admin(bigint,uuid,bigint)') is null then
    raise exception 'fn_bootstrap_child_org_admin failed to install.';
  end if;
  if exists (
    select 1 from information_schema.role_routine_grants
    where routine_schema = 'admin' and routine_name = 'fn_bootstrap_child_org_admin'
      and grantee in ('authenticated', 'anon', 'PUBLIC')
  ) then
    raise exception 'fn_bootstrap_child_org_admin must never be directly callable by a client role -- found an EXECUTE grant to authenticated, anon or PUBLIC.';
  end if;
  if to_regprocedure('admin.fn_complete_organization_setup(jsonb)') is null then
    raise exception 'fn_complete_organization_setup failed to install.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

commit;

-- ── Read-only verify script (run after applying) ────────────────────────────────
-- Confirm no client role can call the bootstrap helper directly:
-- select grantee, privilege_type from information_schema.role_routine_grants
-- where routine_schema = 'admin' and routine_name = 'fn_bootstrap_child_org_admin';
-- (expect zero rows naming authenticated, anon, or PUBLIC)
--
-- Then retry the Create Organization wizard as the same non-global-admin user and confirm the
-- organization and its first ORG_ADMIN are both created. If it instead now fails with
-- "Role % is not enabled for organization %.", see this file's header note on the second,
-- unconfirmed fn_assign_access check.

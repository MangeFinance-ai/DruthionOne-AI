-- Switches the core identity/session/RBAC spine from admin.app_user.user_id (bigint) to
-- auth.users.id (uuid, via auth.uid()) as the primary operational identity key.
--
-- SCOPE (deliberately bounded -- confirmed with the user 2026-09-24):
--   In scope:  admin.user_role, admin.user_organization, admin.user_context,
--              admin.access_change_audit, admin.user_creation_request (actor/manager fields, and
--              -- PART D below -- every function that writes them, so new rows stay populated
--              going forward, not just the historical backfill), wfo.wfo_employee (both existing
--              write paths that link an employee to a login -- PART D -- and the one read path
--              that resolves the signed-in employee -- PART E, including a trigger that keeps
--              wfo_employee.auth_user_id in sync whenever admin.app_user.auth_user_id changes
--              later, which is the only way an invitation-based login ever gets linked), and every
--              function/RLS policy on the direct login -> session -> role/privilege-resolution ->
--              org-switch -> access-control-mutation path.
--   Out of scope (deferred, follow-up passes): the ~30 generic created_by/updated_by audit-trail
--     columns on WFO domain tables (departments, jobs, skills, timesheets, projects, ...) and on
--     admin.organization/admin.role/admin.role_interface_privilege/admin.themes; the app_audit
--     schema's impersonation/login/activity/password-reset audit tables; every frontend
--     TypeScript type that models identity as a numeric user_id (a separate, checkpointed pass).
--
-- admin.app_user IS TRANSITIONAL, NOT PERMANENT. It stays in place for this pass -- still the
-- profile/display table (email, display_name, home org, status), still the FK target for the old
-- bigint columns, and this migration does not touch its schema -- but the direction is retirement
-- via the spec's controlled 6-step process (add + backfill auth_user_id [this migration], stop
-- writing anything new through the bigint path, validate zero live dependents, then drop it in a
-- dedicated follow-up migration once every RPC/RLS/frontend caller has moved off it). An earlier
-- draft of this comment claimed the opposite -- that app_user would stay permanently -- that was
-- wrong and has been corrected; do not carry that framing into future work on this file.
--
-- wfo.wfo_employee.employee_id STAYS uuid. The spec that prompted this migration asked for
-- `employee_id bigint generated always as identity`, but the live column is already uuid and is
-- referenced by FKs from wfo_employee_personal/certification/document, a self-reference
-- (previous_employee_id), wfo_department.manager_employee_id, and
-- admin.user_creation_request.requesting_employee_id. Converting it is a wide-blast-radius
-- migration across 6+ tables and every RPC taking p_employee_id uuid, and was explicitly declined
-- (confirmed with the user 2026-09-24) in favor of keeping employee_id as the internal-only
-- identifier the spec's intent actually needs -- uuid satisfies that just as well as bigint does.
--
-- TRANSITIONAL DESIGN: every table below keeps its existing bigint app_user_id/user_id column
-- (nothing is dropped -- "do not run destructive deletes, preserve audit history"). The new
-- auth_user_id column is added alongside, fully backfilled, and made authoritative for every
-- read on the authorization-critical path. Every RPC whose parameter is a TARGET the frontend
-- already picks from an App User list (fn_assign_access's p_user_ids, fn_remove_access's
-- p_user_id, fn_may_impersonate_in_org's p_user_id, fn_set_user_organization_membership_status's
-- p_user_id) keeps that bigint parameter unchanged -- changing it would require a frontend
-- rewrite, explicitly deferred to a follow-up pass -- but resolves it to an auth_user_id
-- internally before writing or checking anything. Every function that resolves the CALLER's own
-- identity (never a frontend parameter) now uses auth.uid() directly, with no admin.app_user
-- lookup at all, exactly as specified.
--
-- ============================================================================================
-- BACKEND PHASE 1.1 CLOSURE (2026-09-24). What changed in this file after the Phase 1 review, and
-- why. Decisions confirmed with the user on 2026-09-24. The live DruthionOne database was inspected
-- read-only; this migration has NOT been applied anywhere (verified live -- see
-- supabase/audits/live_function_snapshot_20260930230000_2026-09-24.sql).
--
--  D1. LEGACY NUMERIC COLUMNS STAY REQUIRED AND DUAL-WRITTEN. admin.user_role.user_id,
--      admin.user_organization.user_id and admin.user_context.user_id remain NOT NULL (as they are
--      live); nothing here makes them nullable. Every writer of those tables writes the legacy
--      user_id AND the Auth UUID from the same admin.app_user row (PART C for the access-control
--      RPCs, PART F for every other writer), and PART G adds a validate-only trigger that rejects
--      a row whose pair does not match that mapping -- so a future raw writer cannot drift. The
--      legacy columns become nullable, and later droppable, only after the frontend migration and a
--      zero-dependency audit, in a separate migration.
--  D2. THE AUTH UUID IS AUTHORITATIVE FOR EVERY AUTHORIZATION AND SESSION DECISION MADE BY THE
--      FUNCTIONS THIS FILE REPLACES. A legacy id is only ever used to fill a compatibility column.
--  D3. admin.fn_legacy_user_id_for(uuid) RESOLVES ONLY THROUGH THE ONE-TO-ONE admin.app_user MAPPING
--      (unique index uq_app_user_auth_user_id_not_null). The Phase 1 draft inferred it from an
--      arbitrary user_organization / user_role row -- ambiguous with several rows, null with none --
--      and then used "no legacy id" as an authorization refusal. It is no longer used as a gate.
--      EVERY REMAINING USE is temporary and disappears with admin.app_user:
--        - fn_switch_organization, fn_switch_application: admin.user_context.user_id is that table's
--          primary key and NOT NULL. Looked up last, after every authorization check has passed.
--        - fn_assign_access, fn_remove_access, fn_sync_role_holders,
--          fn_grant_application_admin_access_core: the value goes only into NULLABLE legacy actor
--          columns (user_role.assigned_by, access_change_audit.actor_user_id). A null result never
--          fails an operation.
--      (admin.fn_caller_user_id() -- the pre-existing helper that maps the same way -- is still used
--      by the PART D request functions, fn_create_app_user_profile, fn_onboard_organization and the
--      legacy-keyed RLS policies. It is out of scope here and is classified in the closure report.)
--  D4. ACCOUNT-ACTIVE RULE. The live resolvers gate on admin.app_user.status = true
--      (fn_user_holds_admin_role, fn_current_user_role_codes, and the caller/target checks in
--      fn_assign_access, fn_remove_access, fn_sync_role_holders and
--      fn_grant_application_admin_access_core). Deactivating an App User today only flips that flag --
--      nothing bans the Auth user -- so simply dropping the gate would silently turn a deactivated
--      administrator into an active one. The Phase 1 draft did exactly that in
--      fn_user_holds_admin_role(uuid). admin.fn_auth_user_is_active(uuid) is the single replacement:
--      the Auth account exists and is neither banned nor soft-deleted AND the legacy profile, if one
--      exists, has not been deactivated. A MISSING profile row never fails the check. Retiring
--      App User deletes exactly one clause of that one function.
--  D5. fn_grant_application_admin_access_core NOW AUTHORIZES ITS CALLER and is revoked from every
--      client role (it was live with PUBLIC EXECUTE and no caller check). PART F closes every raw
--      writer the Phase 1 draft missed; PART G adds the pair-integrity trigger and the explicit
--      REVOKE/GRANT statements for every new helper.
--  D6. PROVISIONING INVARIANT -- CONFIRMED INTENDED (2026-09-24). fn_effective_interface_privileges(uuid,
--      bigint) grants a user, a platform administrator included, an interface only when its application is
--      actively provisioned to the ACTIVE organization (fn_effective_organization_application). Global
--      application existence alone, or a stale user_role row for a withdrawn application, grants nothing.
--      This narrows the live function's behaviour on purpose; see the comment on that function.
--  Companion migration: 20260930240000_credential_reset_authorization.sql (depends on this file).
-- ============================================================================================

begin;

-- ============================================================================================
-- PART 0: PREFLIGHT. The backfills below assume every admin.app_user row already has an
-- auth_user_id -- true when this file was drafted, but not a structural guarantee (a user
-- provisioned through admin.fn_provision_app_user_from_request has no auth_user_id until the
-- provision-app-user Edge Function links one at invitation time). If that assumption is false by
-- the time this actually runs, fail loudly here with a clear next step instead of letting a
-- downstream ALTER COLUMN ... SET NOT NULL fail with a generic "column contains null values"
-- pointing at the wrong table.
-- ============================================================================================
do $$
declare
  v_unlinked_count int;
begin
  select count(*) into v_unlinked_count from admin.app_user where auth_user_id is null;
  if v_unlinked_count > 0 then
    raise exception 'admin.app_user has % row(s) with no auth_user_id. Every app user must be linked to an Auth account (via provision-app-user or an equivalent) before this migration can run.', v_unlinked_count;
  end if;
end $$;

-- The one-to-one mapping admin.fn_legacy_user_id_for and admin.fn_auth_user_is_active rely on. It
-- already exists live (created by an earlier migration); restated so this file is self-contained.
-- A duplicate auth_user_id in admin.app_user would make the CREATE fail loudly, which is correct.
create unique index if not exists uq_app_user_auth_user_id_not_null
  on admin.app_user (auth_user_id) where auth_user_id is not null;

-- ============================================================================================
-- PART A: SCHEMA -- add auth_user_id columns, backfill, add NOT NULL/UNIQUE only where the
-- backfill is verified 100% complete (checked live before writing this file, and re-verified by
-- the preflight guard above).
-- ============================================================================================

alter table admin.user_role
  add column if not exists auth_user_id uuid references auth.users(id),
  add column if not exists assigned_by_auth_user_id uuid references auth.users(id);

update admin.user_role ur
set auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = ur.user_id and ur.auth_user_id is null;

update admin.user_role ur
set assigned_by_auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = ur.assigned_by and ur.assigned_by_auth_user_id is null and ur.assigned_by is not null;

-- Phase 1, Item B: fail loudly, not silently, if any ACTIVE grant could not be mapped. An
-- inactive/historical row missing auth_user_id is not a data-integrity emergency (nothing reads
-- it for authorization); an ACTIVE one is, because the very next statement makes the column
-- NOT NULL and would otherwise either fail with an opaque constraint error or -- worse, if a row
-- slips in between the backfill above and this check -- silently pass.
do $$
declare
  v_bad_count integer;
begin
  select count(*) into v_bad_count
  from admin.user_role
  where status = true and auth_user_id is null;

  if v_bad_count > 0 then
    raise exception '% active admin.user_role row(s) have no auth_user_id after backfill -- cannot make the column NOT NULL. Remediation: SELECT user_role_id, user_id FROM admin.user_role WHERE status = true AND auth_user_id IS NULL; -- then either link the target admin.app_user row to an auth.users row, or deactivate the stale grant.', v_bad_count;
  end if;
end $$;

alter table admin.user_role alter column auth_user_id set not null;

comment on column admin.user_role.auth_user_id is
  'The operational identity key for this grant -- every authorization read (fn_effective_interface_privileges, RLS) uses this, not user_id. user_id is kept, populated, and FK-valid for backward compatibility during the frontend migration pass; it is not read by any authorization check any more.';

alter table admin.user_organization
  add column if not exists auth_user_id uuid references auth.users(id);

update admin.user_organization uo
set auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = uo.user_id and uo.auth_user_id is null;

-- ⚠️ admin.user_organization carries trg_validate_user_organization_primary, a DEFERRABLE INITIALLY DEFERRED constraint trigger. The
--    backfill UPDATE above queues one event per touched row; left queued, the ALTER TABLE below fails with 55006 (cannot ALTER TABLE
--    because it has pending trigger events) -- confirmed against the live database. Draining the queue HERE, immediately after the
--    UPDATE and before anything else touches this table, makes the trigger run (and validate every backfilled row) at exactly the point
--    in the transaction its own deferred semantics intend, rather than skipping or weakening it. `SET CONSTRAINTS` names this one
--    constraint trigger only; every other deferred constraint in this transaction stays deferred. Schema-qualified: SET CONSTRAINTS
--    resolves an unqualified name against search_path, and this session's search_path (confirmed live: "$user", public, extensions) does
--    not include admin -- an unqualified name here fails with 42704 (constraint does not exist), confirmed against the live database.
set constraints admin.trg_validate_user_organization_primary immediate;

do $$
declare
  v_bad_count integer;
begin
  select count(*) into v_bad_count
  from admin.user_organization
  where status = true and auth_user_id is null;

  if v_bad_count > 0 then
    raise exception '% active admin.user_organization row(s) have no auth_user_id after backfill. Remediation: SELECT user_organization_id, user_id FROM admin.user_organization WHERE status = true AND auth_user_id IS NULL;', v_bad_count;
  end if;
end $$;

alter table admin.user_organization alter column auth_user_id set not null;

alter table admin.user_context
  add column if not exists auth_user_id uuid references auth.users(id);

update admin.user_context uc
set auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = uc.user_id and uc.auth_user_id is null;

do $$
declare
  v_bad_count integer;
  v_dupe_count integer;
begin
  select count(*) into v_bad_count from admin.user_context where auth_user_id is null;
  if v_bad_count > 0 then
    raise exception '% admin.user_context row(s) have no auth_user_id after backfill. Remediation: SELECT user_context_id, user_id FROM admin.user_context WHERE auth_user_id IS NULL;', v_bad_count;
  end if;

  -- The unique index below is the new ON CONFLICT target for fn_switch_organization/
  -- fn_switch_application -- a duplicate here would make those UPSERTs ambiguous, not just fail
  -- the index build.
  select count(*) into v_dupe_count
  from (select auth_user_id from admin.user_context group by auth_user_id having count(*) > 1) d;
  if v_dupe_count > 0 then
    raise exception '% auth_user_id value(s) appear on more than one admin.user_context row. Remediation: SELECT auth_user_id, array_agg(user_context_id) FROM admin.user_context GROUP BY auth_user_id HAVING count(*) > 1; -- keep the most recently updated row per auth_user_id, delete the rest.', v_dupe_count;
  end if;
end $$;

alter table admin.user_context alter column auth_user_id set not null;
-- ⚠️ user_context has no unique constraint on user_id today (its ON CONFLICT target is the
--    physical primary key, verified against pg_constraint) -- add one on auth_user_id so
--    fn_switch_organization/fn_switch_application can use it as their new ON CONFLICT target.
create unique index if not exists user_context_auth_user_id_key on admin.user_context (auth_user_id);

alter table admin.access_change_audit
  add column if not exists actor_auth_user_id uuid references auth.users(id),
  add column if not exists target_auth_user_id uuid references auth.users(id);

update admin.access_change_audit a
set actor_auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = a.actor_user_id and a.actor_auth_user_id is null and a.actor_user_id is not null;

update admin.access_change_audit a
set target_auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = a.target_user_id and a.target_auth_user_id is null and a.target_user_id is not null;

alter table admin.user_creation_request
  add column if not exists requested_by_auth_user_id uuid references auth.users(id),
  add column if not exists approved_by_auth_user_id uuid references auth.users(id),
  add column if not exists rejected_by_auth_user_id uuid references auth.users(id),
  add column if not exists provisioned_by_auth_user_id uuid references auth.users(id),
  add column if not exists manager_auth_user_id uuid references auth.users(id);

update admin.user_creation_request r set requested_by_auth_user_id = au.auth_user_id
from admin.app_user au where au.user_id = r.requested_by_user_id and r.requested_by_auth_user_id is null and r.requested_by_user_id is not null;
update admin.user_creation_request r set approved_by_auth_user_id = au.auth_user_id
from admin.app_user au where au.user_id = r.approved_by_user_id and r.approved_by_auth_user_id is null and r.approved_by_user_id is not null;
update admin.user_creation_request r set rejected_by_auth_user_id = au.auth_user_id
from admin.app_user au where au.user_id = r.rejected_by_user_id and r.rejected_by_auth_user_id is null and r.rejected_by_user_id is not null;
update admin.user_creation_request r set provisioned_by_auth_user_id = au.auth_user_id
from admin.app_user au where au.user_id = r.provisioned_by_user_id and r.provisioned_by_auth_user_id is null and r.provisioned_by_user_id is not null;
update admin.user_creation_request r set manager_auth_user_id = au.auth_user_id
from admin.app_user au where au.user_id = r.manager_user_id and r.manager_auth_user_id is null and r.manager_user_id is not null;

-- No column here is made NOT NULL (a request submitted before its requester ever had an
-- admin.app_user row -- e.g. a very early bootstrap request -- can legitimately have no mappable
-- actor). Still validated for the OPEN/active statuses, where a broken audit trail matters most:
-- an Approved-but-unprovisioned request with no traceable approver is a real gap, a Retired one
-- from months ago is not.
do $$
declare
  v_bad_count integer;
begin
  select count(*) into v_bad_count
  from admin.user_creation_request
  where status not in ('Rejected', 'Retired', 'Provisioned')
    and (
      (requested_by_user_id is not null and requested_by_auth_user_id is null)
      or (manager_user_id is not null and manager_auth_user_id is null)
      or (approved_by_user_id is not null and approved_by_auth_user_id is null)
      or (rejected_by_user_id is not null and rejected_by_auth_user_id is null)
      or (provisioned_by_user_id is not null and provisioned_by_auth_user_id is null)
    );

  if v_bad_count > 0 then
    raise exception '% open admin.user_creation_request row(s) have an actor/manager bigint id that could not be mapped to an auth_user_id. Remediation: SELECT user_creation_request_id, requested_by_user_id, manager_user_id, approved_by_user_id, rejected_by_user_id, provisioned_by_user_id FROM admin.user_creation_request WHERE status NOT IN (''Rejected'',''Retired'',''Provisioned'') AND (requested_by_auth_user_id IS NULL OR (manager_user_id IS NOT NULL AND manager_auth_user_id IS NULL) OR (approved_by_user_id IS NOT NULL AND approved_by_auth_user_id IS NULL) OR (rejected_by_user_id IS NOT NULL AND rejected_by_auth_user_id IS NULL) OR (provisioned_by_user_id IS NOT NULL AND provisioned_by_auth_user_id IS NULL)); -- each such admin.app_user row has no auth_user_id linked yet.', v_bad_count;
  end if;
end $$;

alter table wfo.wfo_employee
  add column if not exists auth_user_id uuid references auth.users(id);

update wfo.wfo_employee e
set auth_user_id = au.auth_user_id
from admin.app_user au
where au.user_id = e.app_user_id and e.auth_user_id is null and e.app_user_id is not null;

do $$
declare
  v_bad_count integer;
  v_dupe_count integer;
begin
  -- An employee with no app_user_id at all is a legitimate no-login employee (spec-required) --
  -- not a failure. An employee LINKED to an app_user that still didn't resolve an auth_user_id
  -- means that app_user row itself has no auth.users link yet, which the unique index below
  -- would otherwise let through silently as "this employee just has no login."
  select count(*) into v_bad_count
  from wfo.wfo_employee
  where employment_status <> 'terminated'
    and app_user_id is not null
    and auth_user_id is null;

  if v_bad_count > 0 then
    raise exception '% active wfo.wfo_employee row(s) are linked to an admin.app_user with no auth_user_id. Remediation: SELECT e.employee_id, e.app_user_id FROM wfo.wfo_employee e JOIN admin.app_user au ON au.user_id = e.app_user_id WHERE e.employment_status <> ''terminated'' AND au.auth_user_id IS NULL; -- link each app_user row to an auth.users row, or send its invitation, before retrying.', v_bad_count;
  end if;

  -- ⚠️ Phase 1.1: PER ORGANIZATION, and over every row, exactly like the index below and like the
  --    existing wfo_employee_org_app_user_key (organization_id, app_user_id). The Phase 1 draft made
  --    this unique per LOGIN across the whole platform, which would have refused a person who is
  --    legitimately an employee of two organizations (same login, two orgs), and whose check only
  --    counted non-terminated rows while the index counted all of them.
  select count(*) into v_dupe_count
  from (
    select organization_id, auth_user_id from wfo.wfo_employee
    where auth_user_id is not null
    group by organization_id, auth_user_id having count(*) > 1
  ) d;
  if v_dupe_count > 0 then
    raise exception '% (organization, auth_user_id) pair(s) are linked to more than one wfo.wfo_employee row. Remediation: SELECT organization_id, auth_user_id, array_agg(employee_id) FROM wfo.wfo_employee WHERE auth_user_id IS NOT NULL GROUP BY 1, 2 HAVING count(*) > 1; -- one login is one employee within an organization.', v_dupe_count;
  end if;
end $$;

create unique index if not exists wfo_employee_auth_user_id_key on wfo.wfo_employee (organization_id, auth_user_id) where auth_user_id is not null;

comment on column wfo.wfo_employee.auth_user_id is
  'auth.users.id -- may be null: an employee (candidate, future hire, non-system worker) can exist with no login. app_user_id is kept for backward compatibility during the frontend migration pass.';

-- ============================================================================================
-- PART B: THE ORACLE CHAIN -- lowest level first. Every function below is either (a) pure
-- caller-identity resolution, which now uses auth.uid() directly with zero admin.app_user
-- lookups, exactly as specified, or (b) keeps its existing bigint parameter for a
-- frontend-supplied TARGET user and translates to auth_user_id internally, so no frontend call
-- site changes in this pass.
-- ============================================================================================

-- fn_auth_user_is_active: Phase 1.1, D4. The ONE definition of "this login is an active account",
-- used wherever the live resolvers read admin.app_user.status. Internal-only (see PART G).
--   * The Auth account must exist and be neither soft-deleted nor banned. (auth.users is read here
--     for the first time by any admin function; the function owner, postgres, has SELECT on it.)
--   * TRANSITIONAL, DENY-ONLY: if the legacy profile row exists and has been deactivated
--     (admin.app_user.status = false) the login is not active. This preserves today's behaviour --
--     deactivating an App User is the only "deactivate this person" control that exists -- without
--     making the row REQUIRED: no profile row => coalesce(..., true) => the check does not fail on it.
--     This clause is the single thing to delete when admin.app_user is retired, provided the
--     deactivation control has by then been moved to the Auth user (ban) or to membership status.
create or replace function admin.fn_auth_user_is_active(p_auth_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select p_auth_user_id is not null
    and exists (
      select 1
      from auth.users u
      where u.id = p_auth_user_id
        and u.deleted_at is null
        and (u.banned_until is null or u.banned_until <= now())
    )
    and coalesce(
      (select au.status from admin.app_user au where au.auth_user_id = p_auth_user_id),
      true
    );
$function$;

-- fn_user_holds_admin_role: internal-only (never called from the frontend directly), so its
-- signature is free to change outright. Was (p_user_id bigint); every caller updated below.
-- ⚠️ Phase 1.1: the live bigint version requires app_user.status = true. The Phase 1 draft of this
--    overload dropped every app_user reference, which would have made a DEACTIVATED administrator
--    an active one. admin.fn_auth_user_is_active carries that rule (and the Auth-side checks) without
--    requiring a profile row.
create or replace function admin.fn_user_holds_admin_role(p_auth_user_id uuid)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
    select admin.fn_auth_user_is_active(p_auth_user_id)
       and exists (
        select 1
        from admin.user_role ur
        join admin.role r
          on r.role_id = ur.role_id
         and r.role_code = 'ADMIN'
         and r.organization_id is null
         and r.status = true
        join admin.organization o
          on o.organization_id = ur.organization_id
         and o.organization_id = admin.fn_provider_organization_id()
         and o.parent_organization_id is null
         and o.status = true
        where ur.auth_user_id = p_auth_user_id
          and ur.status = true
    );
$function$;

-- fn_legacy_user_id_for: Phase 1.1, D3. Internal-only (see PART G). Resolves the legacy bigint
-- admin.app_user.user_id for an Auth identity through the ONE-TO-ONE mapping and nothing else.
-- It never infers a caller's id from a membership or role row (ambiguous with several rows, null
-- with none, and a bootstrap hazard). Null means "no legacy profile row"; callers treat that as a
-- missing COMPATIBILITY value, never as an authorization answer. Temporary: deleted with app_user.
-- Every remaining use is listed in the D3 note at the top of this file.
create or replace function admin.fn_legacy_user_id_for(p_auth_user_id uuid)
returns bigint
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select au.user_id from admin.app_user au where au.auth_user_id = p_auth_user_id;
$function$;

-- fn_effective_interface_privileges: internal-only (Layer 1, no client EXECUTE). Was
-- (p_user_id bigint, p_organization_id bigint); its one caller (fn_has_interface_privilege_in_org)
-- is updated below in the same migration.
--
-- ⚠️ THE PROVISIONING INVARIANT (Phase 1 Item F; extended and CONFIRMED INTENDED by the user on
--    2026-09-24). A user -- a platform administrator included -- can hold an interface here ONLY when
--    that interface's application is actively provisioned to THIS organization, judged by the same
--    entitlement oracle fn_switch_application already trusts (admin.fn_effective_organization_application:
--    global application active, organization active, its own raw organization_application row active,
--    and every ancestor below the provider entitled). The existence of an application in the global
--    catalogue, or of a stale materialized user_role row for an application that has since been
--    withdrawn from the organization, grants nothing.
--      * This is a NARROWING relative to the live function, in two places: the platform-administrator
--        blanket grant (which used to require only an active organization) and ordinary role grants
--        (which never re-checked provisioning after the user_role row was written).
--      * Simulated against live data before this was written: 0 of the 8 active (organization,
--        application) role pairs would lose access, and the platform administrator's
--        (provider organization, ROOT) pair still resolves.
--      * The set of provisioned applications is computed ONCE per call ("provisioned", a handful of rows)
--        and joined -- the oracle is a recursive plpgsql function, so calling it per interface row would
--        cost hundreds of calls per privilege check, and privilege checks sit under RLS.
--      * fn_user_holds_admin_role is likewise evaluated once ("admin_holder"), not per row.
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
  where admin.fn_is_organization_effectively_active(p_organization_id);
$function$;

-- fn_has_interface_privilege_in_org: the RLS-facing choke point every policy funnels through.
-- ⚠️ 20260930230000: NO MORE admin.app_user JOIN. auth.uid() IS the identity fn_effective_
--    interface_privileges now expects directly -- verified live that the old join carried no
--    additional filter (no au.status check existed), so this is a pure simplification, not a
--    behavior change.
create or replace function admin.fn_has_interface_privilege_in_org(p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ'::text)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select exists (
    select 1
    from admin.fn_effective_interface_privileges(auth.uid(), p_organization_id) fp
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    join admin.privilege pr on pr.privilege_id = fp.privilege_id
    where ai.interface_code = any(p_interface_codes)
      and pr.privilege_code = p_privilege_code
  );
$function$;

-- fn_is_confirmed_administrator: no admin.app_user lookup at all any more.
create or replace function admin.fn_is_confirmed_administrator()
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select admin.fn_user_holds_admin_role(auth.uid());
$function$;

-- fn_can_access_organization: both branches that resolved the caller's own identity now use
-- auth_user_id directly.
create or replace function admin.fn_can_access_organization(p_organization_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$

    SELECT
        p_organization_id IS NOT NULL

        AND EXISTS (
            SELECT 1
            FROM admin.organization o
            WHERE o.organization_id = p_organization_id
        )

        AND (
            admin.fn_is_confirmed_administrator()

            OR

            (
                admin.fn_is_organization_effectively_active(p_organization_id)

                AND EXISTS (
                    SELECT 1
                    FROM admin.user_organization uo
                    WHERE uo.auth_user_id = auth.uid()
                      AND uo.organization_id = p_organization_id
                      AND uo.status = true
                )
            )

            OR

            EXISTS (
                SELECT 1
                FROM admin.organization child
                JOIN admin.user_organization uo
                  ON uo.organization_id = child.parent_organization_id
                 AND uo.auth_user_id = auth.uid()
                 AND uo.status = true
                WHERE child.organization_id = p_organization_id
                  AND admin.fn_has_interface_privilege_in_org(
                        child.parent_organization_id, ARRAY['ORGANIZATIONS'], 'READ')
            )

        );

$function$;

-- fn_authorized_organizations: the `caller` CTE now resolves auth.uid() directly, no
-- admin.app_user lookup.
create or replace function admin.fn_authorized_organizations()
returns table(organization_id bigint, parent_organization_id bigint, organization_code character varying, organization_name character varying, status boolean, depth integer, scope_source text, anchor_organization_id bigint)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with recursive

  caller as (
    select auth.uid() as auth_user_id
  ),

  provider_scope as (
    select o.organization_id             as organization_id,
           o.parent_organization_id      as parent_organization_id,
           o.organization_code           as organization_code,
           o.organization_name           as organization_name,
           o.status                      as status,
           0                             as depth,
           'PROVIDER'::text              as scope_source,
           null::bigint                  as anchor_organization_id
    from admin.organization o
    where coalesce(admin.fn_is_confirmed_administrator(), false)
  ),

  candidates as (
    select distinct uo.organization_id as organization_id
    from admin.user_organization uo
    join caller c on c.auth_user_id = uo.auth_user_id
    where uo.status = true
      and uo.organization_id is not null
    union
    select distinct ur.organization_id
    from admin.user_role ur
    join caller c on c.auth_user_id = ur.auth_user_id
    where ur.status = true
      and ur.organization_id is not null
  ),

  candidate_orgs as (
    select o.organization_id as organization_id
    from candidates cd
    join admin.organization o on o.organization_id = cd.organization_id
    where o.status = true
  ),

  anchors as (
    select co.organization_id as organization_id
    from candidate_orgs co
    where admin.fn_has_interface_privilege_in_org(
            co.organization_id, array['ORGANIZATIONS'], 'READ')
  ),

  walk as (
    select a.organization_id                 as organization_id,
           a.organization_id                 as anchor_organization_id,
           0                                 as depth,
           array[a.organization_id]          as visited
    from anchors a
    union all
    select child.organization_id,
           w.anchor_organization_id,
           w.depth + 1,
           array_append(w.visited, child.organization_id)
    from walk w
    join admin.organization child
      on child.parent_organization_id = w.organization_id
    where child.status = true
      and not (child.organization_id = any (w.visited))
      and w.depth < 32
  ),

  anchored_scope as (
    select o.organization_id        as organization_id,
           o.parent_organization_id as parent_organization_id,
           o.organization_code      as organization_code,
           o.organization_name      as organization_name,
           o.status                 as status,
           w.depth                  as depth,
           case when w.depth = 0 then 'ADMIN_ANCHOR'::text else 'SUBTREE'::text end as scope_source,
           w.anchor_organization_id as anchor_organization_id
    from walk w
    join admin.organization o on o.organization_id = w.organization_id
  ),

  membership_scope as (
    select o.organization_id        as organization_id,
           o.parent_organization_id as parent_organization_id,
           o.organization_code      as organization_code,
           o.organization_name      as organization_name,
           o.status                 as status,
           0                        as depth,
           'MEMBERSHIP'::text       as scope_source,
           null::bigint             as anchor_organization_id
    from admin.user_organization uo
    join caller c on c.auth_user_id = uo.auth_user_id
    join admin.organization o on o.organization_id = uo.organization_id
    where uo.status = true
      and o.status = true
  ),

  combined as (
    select * from provider_scope
    union all
    select * from anchored_scope
    union all
    select * from membership_scope
  ),

  ranked as (
    select cb.*,
           row_number() over (
             partition by cb.organization_id
             order by case cb.scope_source
                        when 'PROVIDER'     then 1
                        when 'ADMIN_ANCHOR' then 2
                        when 'SUBTREE'      then 3
                        when 'MEMBERSHIP'   then 4
                        else 5
                      end,
                      cb.depth,
                      cb.anchor_organization_id nulls first,
                      cb.organization_id
           ) as rn
    from combined cb
  )

  select r.organization_id,
         r.parent_organization_id,
         r.organization_code,
         r.organization_name,
         r.status,
         r.depth,
         r.scope_source,
         r.anchor_organization_id
  from ranked r
  where r.rn = 1
  order by r.organization_id;
$function$;

-- fn_caller_organization_id: Phase 1, Item C. admin.app_user is no longer read at all -- neither
-- for the session lookup nor for the home-organization fallback. The fallback is now the same
-- "primary membership" admin.user_organization already carries for exactly this purpose (see
-- fn_onboard_organization's is_primary insert): a real, auth_user_id-keyed row, not a copy of the
-- same fact living on the profile table.
create or replace function admin.fn_caller_organization_id()
returns bigint
language sql
stable
set search_path to 'admin', 'auth', 'pg_temp'
as $function$
  SELECT COALESCE(
    (SELECT uc.active_organization_id FROM admin.user_context uc WHERE uc.auth_user_id = auth.uid()),
    (SELECT uo.organization_id FROM admin.user_organization uo
       WHERE uo.auth_user_id = auth.uid() AND uo.is_primary = true AND uo.status = true
       LIMIT 1)
  )
$function$;

-- fn_current_user_role_codes: no admin.app_user lookup any more. ⚠️ Phase 1.1: the live version
-- requires app_user.status = true; admin.fn_auth_user_is_active keeps that behaviour without the row.
create or replace function admin.fn_current_user_role_codes()
returns table(application_id bigint, role_code text)
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  select distinct r.application_id, r.role_code
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id and r.status = true
  where ur.auth_user_id = auth.uid() and ur.status = true
    and admin.fn_auth_user_is_active(auth.uid());
$function$;

-- fn_may_impersonate_in_org: Phase 1, Item C/D. p_user_id KEEPS its bigint signature (frontend
-- compatibility, unchanged this phase) but is no longer trusted for authorization at all --
-- previously this looked up admin.app_user BY the frontend-supplied p_user_id with no check that
-- it was actually the caller's own id, which meant a client that sent someone else's bigint id got
-- an impersonation-eligibility answer computed for a DIFFERENT person's privileges, not its own. A
-- SECURITY DEFINER function has the real caller identity for free via auth.uid(); both branches
-- below now use only that, never admin.app_user, never the parameter.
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
  if p_user_id is null or p_organization_id is null or auth.uid() is null then
    return false;
  end if;

  if admin.fn_user_holds_admin_role(auth.uid()) then
    return exists (
      select 1 from admin.organization
      where organization_id = p_organization_id and status = true
    );
  end if;

  select role_id into v_org_admin_role
  from admin.role
  where role_code = 'ORG_ADMIN' and organization_id is null and status = true;

  if v_org_admin_role is null then
    return false;
  end if;

  return exists (
    select 1
    from admin.fn_authorized_organizations() ao
    join admin.user_role ur
      on ur.auth_user_id = auth.uid()
     and ur.role_id = v_org_admin_role
     and ur.organization_id = ao.anchor_organization_id
     and ur.status = true
    where ao.organization_id = p_organization_id
      and ao.status = true
  );
end;
$function$;

-- fn_switch_organization / fn_switch_application: Phase 1, Item C. admin.app_user is no longer
-- consulted at all -- not for membership/role checks (already auth_user_id-based before this
-- pass), and not for the "does a session identity exist" guard either. That guard now asks the
-- same question admin.fn_can_access_organization/admin.fn_is_confirmed_administrator already ask
-- elsewhere: does this auth_user_id hold ANY active membership or role assignment. v_user_id is
-- resolved only as the legacy compatibility value user_context.user_id still carries (kept,
-- nothing dropped) -- via admin.fn_legacy_user_id_for, never via admin.app_user.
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
-- PART C: MUTATIONS. p_user_ids/p_user_id parameters stay bigint (frontend-supplied targets,
-- unchanged this pass) and are translated to auth_user_id internally wherever a row is written.
-- ============================================================================================

-- fn_assign_access: the ONE shared materialization primitive (Task A/B/C all funnel through
-- this). Caller resolution simplified to auth.uid() for the ADMIN-role check; the INSERT now
-- carries auth_user_id (resolved from the target's app_user row) and assigned_by_auth_user_id
-- (the caller, directly) alongside the existing bigint columns.
--
-- ⚠️ Phase 1, Item D (20260930230000 follow-up): the target's auth_user_id is now resolved ONCE
-- per FOREACH iteration (v_target_auth_user_id) and used for every membership/dedupe check on
-- that target -- the membership check, the existing-global-ADMIN check, and both "does a row like
-- this already exist" checks around the INSERT all key on it instead of the legacy bigint
-- v_user_id. v_user_id itself is kept only as (a) the array-iteration value and (b) the legacy
-- compatibility columns (user_id, assigned_by) the INSERT still writes.
create or replace function admin.fn_assign_access(p_user_ids bigint[], p_organization_ids bigint[], p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$

DECLARE
    v_caller_id bigint;

    v_user_id bigint;
    v_org_id bigint;
    v_target_auth_user_id uuid;

    v_created_total integer := 0;
    v_skipped_total integer := 0;
    v_row_count integer;

    v_invalid_user_ids bigint[];
    v_invalid_org_ids bigint[];
    v_unlinked_user_ids bigint[];

BEGIN

    IF p_user_ids IS NULL
       OR array_length(p_user_ids, 1) IS NULL
    THEN
        RAISE EXCEPTION
            'At least one app user is required.';
    END IF;


    IF p_organization_ids IS NULL
       OR array_length(p_organization_ids, 1) IS NULL
    THEN
        RAISE EXCEPTION
            'At least one organization is required.';
    END IF;


    IF p_role_id IS NULL THEN
        RAISE EXCEPTION
            'A role is required.';
    END IF;


    -- ⚠️ Phase 1, Item D: caller identity no longer resolved via admin.app_user. v_caller_id is
    -- kept ONLY as the value the legacy admin.user_role.assigned_by compatibility column still
    -- carries -- the actual authorization decisions below (fn_user_holds_admin_role,
    -- fn_can_access_organization, fn_has_interface_privilege_in_org) already take auth.uid()
    -- directly and never consult v_caller_id.
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION
            'Authentication is required.';
    END IF;

    -- ⚠️ Phase 1.1, D3/D4: the caller must be an ACTIVE ACCOUNT (Auth-side, plus the deny-only legacy
    --    deactivation flag -- the live version required app_user.status = true here). A missing legacy
    --    profile row does NOT fail the operation: v_caller_id is a nullable compatibility value for
    --    user_role.assigned_by only.
    IF NOT admin.fn_auth_user_is_active(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;

    v_caller_id := admin.fn_legacy_user_id_for(auth.uid());


    IF NOT EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.status = true
    ) THEN

        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;

    END IF;


    IF EXISTS (
        SELECT 1
        FROM admin.role r
        WHERE r.role_id = p_role_id
          AND r.role_code = 'ADMIN'
          AND r.status = true
    )
    -- ⚠️ 20260930230000: auth.uid() DIRECTLY -- fn_user_holds_admin_role now takes the caller's
    --    auth identity, not a resolved app_user bigint.
    AND NOT admin.fn_user_holds_admin_role(auth.uid())
    THEN

        RAISE EXCEPTION
            'Only a confirmed System Administrator may assign the ADMIN role.';

    END IF;


    SELECT array_agg(DISTINCT u)
    INTO v_invalid_user_ids

    FROM unnest(p_user_ids) AS x(u)

    -- ⚠️ Phase 1.1, D4: a target is invalid when the frontend-supplied bigint resolves to no profile
    --    (the boundary translation below cannot proceed) or to a LINKED login that is not an active
    --    account. A profile with no linked login passes here and is refused, with a clearer message,
    --    by the unlinked check that follows.
    WHERE NOT EXISTS (
        SELECT 1
        FROM admin.app_user au
        WHERE au.user_id = u
          AND (
              au.auth_user_id IS NULL
              OR admin.fn_auth_user_is_active(au.auth_user_id)
          )
    );


    IF v_invalid_user_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested users are invalid or inactive.'
        USING DETAIL =
            jsonb_build_object(
                'rejected_user_ids',
                v_invalid_user_ids
            )::text;

    END IF;


    -- ⚠️ 20260930230000: admin.user_role.auth_user_id is NOT NULL as of this migration, and it is
    -- resolved below from the target's admin.app_user row. A user provisioned through the "user
    -- creation request" path can have status = true with auth_user_id still null (no Auth account
    -- until they accept their invitation) -- without this check, such a target would hit the raw
    -- NOT NULL constraint on INSERT instead of a message that says what to do about it.
    SELECT array_agg(DISTINCT u)
    INTO v_unlinked_user_ids

    FROM unnest(p_user_ids) AS x(u)

    WHERE EXISTS (
        SELECT 1
        FROM admin.app_user au
        WHERE au.user_id = u
          AND au.auth_user_id IS NULL
    );


    IF v_unlinked_user_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested users do not yet have a linked login and cannot be granted access until they accept their invitation.'
        USING DETAIL =
            jsonb_build_object(
                'unlinked_user_ids',
                v_unlinked_user_ids
            )::text;

    END IF;


    SELECT array_agg(DISTINCT o)
    INTO v_invalid_org_ids

    FROM unnest(p_organization_ids) AS x(o)

    WHERE NOT EXISTS (
        SELECT 1
        FROM admin.organization org
        WHERE org.organization_id = o
          AND org.status = true
    );


    IF v_invalid_org_ids IS NOT NULL THEN

        RAISE EXCEPTION
            'One or more requested organizations are invalid or inactive.'
        USING DETAIL =
            jsonb_build_object(
                'rejected_organization_ids',
                v_invalid_org_ids
            )::text;

    END IF;


    FOREACH v_org_id IN ARRAY p_organization_ids
    LOOP

        IF NOT (
            (
                admin.fn_is_confirmed_administrator()
                AND admin.fn_organization_has_no_role_holders(v_org_id)
            )

            OR (
                admin.fn_can_access_organization(v_org_id)

                AND admin.fn_has_interface_privilege_in_org(
                    v_org_id,
                    ARRAY[
                        'USER_ROLES',
                        'ACCESS_ASSIGNMENTS',
                        'ACCESS_USER_ASSIGNMENTS'
                    ],
                    'CREATE'
                )
            )
        )
        THEN

            RAISE EXCEPTION
                'You do not have permission to assign access in organization %.',
                v_org_id;

        END IF;


        IF NOT EXISTS (
            SELECT 1

            FROM admin.role r

            WHERE r.role_id = p_role_id
              AND r.role_code = 'ADMIN'
              AND r.organization_id IS NULL
              AND admin.fn_is_confirmed_administrator()
        )
        AND NOT EXISTS (
            SELECT 1

            FROM admin.organization_role oro

            WHERE oro.organization_id = v_org_id
              AND oro.role_id = p_role_id
              AND oro.status = true
        )
        THEN

            RAISE EXCEPTION
                'Role % is not enabled for organization %.',
                p_role_id,
                v_org_id;

        END IF;


        FOREACH v_user_id IN ARRAY p_user_ids
        LOOP

            -- ⚠️ Phase 1, Item D: translate the bigint target to its auth_user_id ONCE here (this
            -- IS the RPC-boundary translation Item D asks for -- admin.app_user is the only
            -- authoritative bigint-to-uuid map, so reading it for this one purpose is not an
            -- authorization check, it's identity resolution). Every check and write below that
            -- concerns THIS target uses v_target_auth_user_id, never v_user_id, from here on.
            SELECT au.auth_user_id INTO v_target_auth_user_id
            FROM admin.app_user au
            WHERE au.user_id = v_user_id;

            IF NOT EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
            )
            AND NOT EXISTS (
                SELECT 1

                FROM admin.user_organization uo

                WHERE uo.auth_user_id = v_target_auth_user_id
                  AND uo.organization_id = v_org_id
                  AND uo.status = true
            )
            THEN

                RAISE EXCEPTION
                    'User % is not an active member of organization %.',
                    v_user_id,
                    v_org_id;

            END IF;


            IF EXISTS (
                SELECT 1
                FROM admin.role r
                WHERE r.role_id = p_role_id
                  AND r.role_code = 'ADMIN'
                  AND r.organization_id IS NULL
            )
            THEN

                IF NOT EXISTS (
                    SELECT 1
                    FROM admin.organization o
                    WHERE o.organization_id = v_org_id
                      AND o.organization_id = admin.fn_provider_organization_id()
                      AND o.parent_organization_id IS NULL
                      AND o.status = true
                )
                THEN

                    RAISE EXCEPTION
                        'Global ADMIN may only be anchored to DRUTHION_PLATFORM Operations.';

                END IF;


                IF EXISTS (
                    SELECT 1
                    FROM admin.user_role ur
                    WHERE ur.auth_user_id = v_target_auth_user_id
                      AND ur.role_id = p_role_id
                      AND ur.organization_id = v_org_id
                      AND ur.status = true
                )
                THEN
                    v_skipped_total := v_skipped_total + 1;
                    CONTINUE;
                END IF;


                RAISE EXCEPTION
                    'New global ADMIN anchors must be created through the dedicated Platform Administrator workflow.';

            END IF;


            -- ⚠️ 20260930230000: auth_user_id AND assigned_by_auth_user_id ADDED. Resolved once
            --    per target user via a scalar subquery -- the target's app_user row is already
            --    guaranteed to exist and be active by the validation above.
            INSERT INTO admin.user_role (
                user_id,
                auth_user_id,
                role_id,
                organization_id,
                application_id,
                module_id,
                interface_id,
                status,
                assigned_by,
                assigned_by_auth_user_id
            )

            SELECT
                v_user_id,
                v_target_auth_user_id,
                p_role_id,
                v_org_id,
                ai.application_id,
                ai.module_id,
                ai.interface_id,
                true,
                v_caller_id,
                auth.uid()

            FROM admin.role_interface_privilege rip

            JOIN admin.application_interface ai
              ON ai.interface_id = rip.interface_id
             AND ai.status = true

            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id = ai.application_id
             AND am.status = true

            JOIN admin.application a
              ON a.application_id = ai.application_id
             AND a.status = true

            JOIN admin.organization_application oa
              ON oa.organization_id = v_org_id
             AND oa.application_id = ai.application_id
             AND oa.status = true

            JOIN admin.role_application ra
              ON ra.role_id = p_role_id
             AND ra.application_id = ai.application_id
             AND ra.status = true

            WHERE rip.role_id = p_role_id
              AND rip.status = true
              AND rip.effect = 'ALLOW'

              AND admin.fn_is_valid_user_role_assignment(
                  v_user_id,
                  p_role_id,
                  v_org_id,
                  ai.application_id,
                  ai.module_id,
                  ai.interface_id
              )

              AND NOT EXISTS (
                  SELECT 1

                  FROM admin.user_role existing

                  WHERE existing.auth_user_id = v_target_auth_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;

            v_created_total :=
                v_created_total + v_row_count;


            SELECT count(*)
            INTO v_row_count

            FROM admin.role_interface_privilege rip

            JOIN admin.application_interface ai
              ON ai.interface_id = rip.interface_id
             AND ai.status = true

            JOIN admin.organization_application oa
              ON oa.organization_id = v_org_id
             AND oa.application_id = ai.application_id
             AND oa.status = true

            JOIN admin.role_application ra
              ON ra.role_id = p_role_id
             AND ra.application_id = ai.application_id
             AND ra.status = true

            WHERE rip.role_id = p_role_id
              AND rip.status = true
              AND rip.effect = 'ALLOW'

              AND EXISTS (
                  SELECT 1

                  FROM admin.user_role existing

                  WHERE existing.auth_user_id = v_target_auth_user_id
                    AND existing.organization_id = v_org_id
                    AND existing.role_id = p_role_id
                    AND existing.interface_id = ai.interface_id
                    AND existing.status = true
              );


            v_skipped_total :=
                v_skipped_total
                + greatest(
                    v_row_count - v_created_total,
                    0
                );

        END LOOP;

    END LOOP;


    RETURN jsonb_build_object(
        'role_id',
        p_role_id,

        'users_processed',
        array_length(p_user_ids, 1),

        'organizations_processed',
        array_length(p_organization_ids, 1),

        'rows_created',
        v_created_total,

        'rows_skipped_existing',
        v_skipped_total
    );

END;
$function$;

-- fn_remove_access: Phase 1, Item D. Caller identity resolved via admin.fn_legacy_user_id_for
-- (no admin.app_user read for the caller). The TARGET's auth_user_id is resolved once, right
-- after validation, via admin.app_user (the boundary translation Item D asks for -- p_user_id is
-- still the frontend-supplied bigint) and every subsequent role lookup, the removal UPDATE, and
-- the remaining-admin exclusion key on it instead of the legacy bigint.
-- ⚠️ Phase 1.1: NO ADMIN.APP_USER JOIN REMAINS IN THE AUTHORIZATION LOGIC. The remaining-admin count
-- asks whether each other holder is an active ACCOUNT (admin.fn_auth_user_is_active) -- so an admin
-- without a profile row is still counted, and a deactivated one still is not -- and the caller must
-- be an active account rather than have a profile row. The legacy caller id is a nullable
-- compatibility value for access_change_audit.actor_user_id only; it can no longer fail the call.
create or replace function admin.fn_remove_access(p_user_id bigint, p_organization_id bigint, p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller_id bigint;
  v_target_auth_user_id uuid;
  v_previous_roles bigint[];
  v_resulting_roles bigint[];
  v_interface_ids bigint[];
  v_deactivated int := 0;
  v_audit_id bigint;
  v_is_admin_role boolean;
  v_remaining_admins int;
begin
  if p_user_id is null or p_organization_id is null or p_role_id is null then
    raise exception 'A user, an organization, and a role are all required.';
  end if;

  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.';
  end if;
  v_caller_id := admin.fn_legacy_user_id_for(auth.uid());

  select au.auth_user_id into v_target_auth_user_id from admin.app_user au where au.user_id = p_user_id;

  if not exists (
    select 1
    from admin.user_role ur
    join admin.fn_effective_interface_privileges(auth.uid(), ur.organization_id) fp on true
    join admin.application_interface ai on ai.interface_id = fp.interface_id
    where ur.auth_user_id = auth.uid() and ur.organization_id = p_organization_id and ur.status = true
      and ai.interface_code in ('USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS')
  ) then
    raise exception 'You do not have permission to remove access in organization %.', p_organization_id
      using detail = jsonb_build_object('unauthorized_organization_id', p_organization_id)::text;
  end if;

  select coalesce(array_agg(distinct ur.role_id), '{}') into v_previous_roles
  from admin.user_role ur
  where ur.auth_user_id = v_target_auth_user_id and ur.organization_id = p_organization_id and ur.status = true;

  if not (p_role_id = any(v_previous_roles)) then
    raise exception 'That user holds no active assignment for this role in this organization.'
      using detail = jsonb_build_object('user_id', p_user_id, 'organization_id', p_organization_id, 'role_id', p_role_id)::text;
  end if;

  select (r.role_code = 'ADMIN') into v_is_admin_role
  from admin.role r where r.role_id = p_role_id;

  if v_is_admin_role then
    select count(distinct ur.auth_user_id) into v_remaining_admins
    from admin.user_role ur
    where ur.organization_id = p_organization_id and ur.role_id = p_role_id and ur.status = true
      and ur.auth_user_id <> v_target_auth_user_id
      and admin.fn_auth_user_is_active(ur.auth_user_id);

    if v_remaining_admins = 0 then
      raise exception 'Refusing to remove the last System Administrator in organization % -- no one would be able to grant it back.', p_organization_id
        using detail = jsonb_build_object('organization_id', p_organization_id, 'role_id', p_role_id)::text;
    end if;
  end if;

  select coalesce(array_agg(distinct ur.interface_id), '{}') into v_interface_ids
  from admin.user_role ur
  where ur.auth_user_id = v_target_auth_user_id and ur.organization_id = p_organization_id
    and ur.role_id = p_role_id and ur.status = true;

  update admin.user_role
  set status = false, updated_at = now()
  where auth_user_id = v_target_auth_user_id and organization_id = p_organization_id
    and role_id = p_role_id and status = true;
  get diagnostics v_deactivated = row_count;

  select coalesce(array_agg(distinct ur.role_id), '{}') into v_resulting_roles
  from admin.user_role ur
  where ur.auth_user_id = v_target_auth_user_id and ur.organization_id = p_organization_id and ur.status = true;

  insert into admin.access_change_audit
    (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
     previous_role_ids, resulting_role_ids, interface_ids, rows_deactivated)
  values
    ('REMOVE', v_caller_id, p_user_id, auth.uid(), v_target_auth_user_id, p_organization_id, p_role_id,
     v_previous_roles, v_resulting_roles, v_interface_ids, v_deactivated)
  returning access_change_audit_id into v_audit_id;

  return jsonb_build_object(
    'ok', true,
    'action', 'REMOVE',
    'audit_reference', v_audit_id,
    'user_id', p_user_id,
    'organization_id', p_organization_id,
    'role_id', p_role_id,
    'affected_table', 'user_role',
    'rows_deactivated', v_deactivated,
    'previous_role_ids', v_previous_roles,
    'resulting_role_ids', v_resulting_roles,
    'interface_ids', v_interface_ids,
    'completed_at', now()
  );
end;
$function$;

-- fn_grant_application_admin_access_core (Task C): audit insert carries actor_auth_user_id directly.
-- It delegates all materialization to fn_assign_access, which is auth_user_id-aware.
--
-- ⚠️ Phase 1.1: THIS FUNCTION NOW VALIDATES ITS CALLER, AND IS NO LONGER EXECUTABLE BY ANY CLIENT ROLE.
--    Live it had PUBLIC EXECUTE (proacl {=X/postgres,...}) and no caller check, so any client could call it
--    -- before fn_assign_access's own authorization is reached -- and the "enable the template for this
--    organization" INSERT below commits whenever the organization has no Organization Admin yet. Two
--    layers now: PART G revokes EXECUTE from public/anon/authenticated/service_role (its only legitimate
--    callers are SECURITY DEFINER functions owned by postgres), and this check runs first, before any
--    read that could disclose provisioning state and before any write.
--
--    THE CHECK IS NOT fn_is_confirmed_administrator() ALONE, ON PURPOSE. fn_provision_organization calls
--    this while a NON-ROOT Organization Admin creates their OWN descendant organization (its own comment
--    says so), and that caller has no privileges in the organization that does not yet have any role
--    holder. The authority that already authorized that whole operation is fn_can_create_organization on
--    the new organization's PARENT, so that is the second branch: platform administrator, OR authorized to
--    create organizations under this organization's parent. The public wrapper
--    fn_grant_application_admin_access still requires a confirmed administrator, and still does first.
--
--    Org-admin discovery keys on the Auth UUID, requires an ACTIVE membership in this organization
--    (fn_assign_access refuses a non-member and would abort the whole grant for one stale row) and an
--    active account (D4) -- the live version joined admin.app_user with status = true.
create or replace function admin.fn_grant_application_admin_access_core(p_organization_id bigint, p_application_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_role_code text;
  v_role_id bigint;
  v_org_admin_ids bigint[];
  v_assign_result jsonb;
  v_caller_id bigint;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  if not (
    admin.fn_is_confirmed_administrator()
    or admin.fn_can_create_organization(
         (select o.parent_organization_id from admin.organization o where o.organization_id = p_organization_id)
       )
  ) then
    raise exception 'You are not authorized to grant application administrator access in organization %.', p_organization_id;
  end if;

  -- Nullable compatibility value for access_change_audit.actor_user_id; never an authorization input (D3).
  v_caller_id := admin.fn_legacy_user_id_for(auth.uid());

  if not exists (
    select 1 from admin.organization_application oa
    where oa.organization_id = p_organization_id and oa.application_id = p_application_id and oa.status = true
  ) then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'Application is not actively provisioned to this organization.');
  end if;

  select a.default_admin_role_code into v_role_code from admin.application a where a.application_id = p_application_id;
  if v_role_code is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'No administrator role is configured for this application.');
  end if;

  select role_id into v_role_id from admin.role where role_code = v_role_code and organization_id is null and status = true;
  if v_role_id is null then
    return jsonb_build_object('admin_role_id', null, 'org_admins_granted', 0, 'note', 'The configured administrator role template is missing or inactive.');
  end if;

  -- Enable the template for this organization -- the same opt-in admin.fn_assign_access already
  -- reads for every ordinary role; never cloned, never duplicated per organization.
  insert into admin.organization_role (organization_id, role_id, status)
  select p_organization_id, v_role_id, true
  where not exists (select 1 from admin.organization_role where organization_id = p_organization_id and role_id = v_role_id);

  select array_agg(distinct ur.user_id) into v_org_admin_ids
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
  join admin.user_organization uo
    on uo.auth_user_id = ur.auth_user_id and uo.organization_id = ur.organization_id and uo.status = true
  where ur.organization_id = p_organization_id and ur.status = true
    and admin.fn_auth_user_is_active(ur.auth_user_id);

  if v_org_admin_ids is null or array_length(v_org_admin_ids, 1) is null then
    return jsonb_build_object('admin_role_id', v_role_id, 'org_admins_granted', 0, 'note', 'No active Organization Admin was found for this organization yet.');
  end if;

  -- admin.fn_assign_access owns every rule about what may be materialized (active membership,
  -- active provisioning, role_application, no duplicate rows) -- none of it is reimplemented here,
  -- and it is naturally idempotent: retrying this whole routine skips rows it already created.
  v_assign_result := admin.fn_assign_access(v_org_admin_ids, ARRAY[p_organization_id], v_role_id);

  -- ⚠️ Phase 1.1: AUDITED ONLY WHEN SOMETHING WAS GRANTED. This routine is idempotent by design (a retry re-runs
  --    it and fn_assign_access skips rows that exist), so an unconditional audit insert wrote a new "ASSIGN, 0 rows"
  --    audit record on every retry and every no-op pass. An ASSIGN audit row now means rows were created.
  if coalesce((v_assign_result ->> 'rows_created')::int, 0) > 0 then
    insert into admin.access_change_audit
      (action, actor_user_id, target_user_id, actor_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
    values
      ('ASSIGN', v_caller_id, null, auth.uid(), p_organization_id, v_role_id, '{}', ARRAY[v_role_id], (v_assign_result ->> 'rows_created')::int);
  end if;

  return jsonb_build_object(
    'admin_role_id', v_role_id,
    'org_admins_granted', array_length(v_org_admin_ids, 1),
    'assign_result', v_assign_result
  );
end;
$$;

-- ============================================================================================
-- PART D: FORWARD-WRITE PARITY. Part A backfilled the auth_user_id columns admin.user_creation_
-- request and wfo.wfo_employee gained -- but backfill only covers HISTORY. Nothing yet writes
-- those columns for a row created or updated AFTER this migration runs, which would leave every
-- new user-creation-request and every new employee-login link right back at auth_user_id = null,
-- silently defeating the point of adding the column. Same signatures as today (identical to their
-- last definition in 20260930220000_application_provisioning_admin_grant.sql / 20260930130000_
-- wfo_hire_employee_foundation.sql / 20260916120000_user_creation_request.sql), so CREATE OR
-- REPLACE reuses the existing objects and grants -- no frontend or caller changes needed.
-- ============================================================================================

create or replace function admin.fn_submit_user_creation_request(p_requested_organization_id bigint, p_requested_application_id bigint, p_requested_role_id bigint, p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_user_id bigint, p_requested_start_date date, p_requesting_employee_id uuid default null)
 returns admin.user_creation_request
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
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

  if p_requesting_employee_id is not null and not exists (
    select 1 from wfo.wfo_employee
    where employee_id = p_requesting_employee_id
      and organization_id = p_requested_organization_id
      and app_user_id is null
  ) then
    raise exception 'The requesting employee was not found, belongs to a different organization, or already has a linked login.';
  end if;

  -- ⚠️ 20260930230000: requested_by_auth_user_id/manager_auth_user_id populated going forward --
  --    see PART D header. manager_auth_user_id is a scalar lookup so a manager without an Auth
  --    account yet (rare, but possible) stores null rather than failing the whole request.
  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status,
    requesting_employee_id, requested_by_auth_user_id, manager_auth_user_id
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted',
    p_requesting_employee_id, auth.uid(),
    (select au.auth_user_id from admin.app_user au where au.user_id = p_manager_user_id)
  )
  returning * into v_row;

  return v_row;
end;
$function$;

create or replace function admin.fn_approve_user_creation_request(p_request_id bigint)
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
  set status = 'Approved', approved_by_user_id = v_caller_user_id, approved_by_auth_user_id = auth.uid(), approved_at = now()
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$$;

create or replace function admin.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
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
  set status = 'Rejected', rejected_by_user_id = v_caller_user_id, rejected_by_auth_user_id = auth.uid(), rejection_reason = btrim(p_reason)
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$$;

create or replace function admin.fn_provision_app_user_from_request(p_request_id bigint)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'admin', 'pg_temp'
as $function$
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

  v_sequence := pg_get_serial_sequence('admin.app_user', 'user_id');
  v_new_user_id := nextval(v_sequence);

  insert into admin.app_user (user_id, organization_id, email, display_name, first_name, last_name, status, user_code)
  overriding system value
  values (v_new_user_id, v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true, 'USR' || lpad(v_new_user_id::text, 6, '0'));

  update admin.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_by_auth_user_id = auth.uid(), provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  -- ⚠️ 20260930220000: CLOSES THE EMPLOYEE-LOGIN LOOP. This request may have come from
  --    wfo.fn_request_employee_login (requesting_employee_id set), in which case the employee row
  --    wfo.fn_hire_employee already created still has app_user_id null -- this is the one and
  --    only place that back-fill happens, guarded by "still unlinked" so a request approved
  --    twice, or a race with a manual Link Existing Login, can never overwrite an existing link.
  -- ⚠️ 20260930230000: also sets auth_user_id from the just-inserted app_user row. It is null at
  --    this exact moment for this flow -- provision-app-user (the invitation Edge Function) is
  --    what actually links admin.app_user.auth_user_id, afterward -- but writing it here too
  --    keeps this function correct if that ever changes, at zero cost today.
  if v_row.requesting_employee_id is not null then
    update wfo.wfo_employee
    set app_user_id = v_new_user_id,
        auth_user_id = (select au.auth_user_id from admin.app_user au where au.user_id = v_new_user_id)
    where employee_id = v_row.requesting_employee_id
      and organization_id = v_row.requested_organization_id
      and app_user_id is null;
  end if;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$function$;

-- wfo.fn_link_employee_login: the manual "link an existing login" path. Same fix as above -- set
-- auth_user_id alongside app_user_id, from whatever the target login's admin.app_user row holds
-- right now (often already populated here, since linking an existing login usually happens after
-- that login has activated).
create or replace function wfo.fn_link_employee_login(p_employee_id uuid, p_user_id bigint)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'Not authorized to link a login for this employee.' using errcode = '42501';
  end if;
  if not exists (select 1 from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org) then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if not exists (select 1 from admin.user_organization uo where uo.user_id = p_user_id and uo.organization_id = v_org and uo.status) then
    raise exception 'That login does not belong to this organization.' using errcode = '42501';
  end if;
  if exists (select 1 from wfo.wfo_employee where app_user_id = p_user_id and organization_id = v_org and employment_status <> 'terminated' and employee_id <> p_employee_id) then
    raise exception 'That login is already linked to another active employee.' using errcode = '23505';
  end if;

  update wfo.wfo_employee
  set app_user_id = p_user_id,
      auth_user_id = (select au.auth_user_id from admin.app_user au where au.user_id = p_user_id)
  where employee_id = p_employee_id and organization_id = v_org;
end;
$function$;

-- ============================================================================================
-- PART E: PHASE 1, ITEM E -- EMPLOYEE LOGIN RESOLUTION, AND THE ONE GAP PART D LEFT OPEN.
--
-- E.1: wfo.fn_current_employee_id() (defined in 20260930130000_wfo_hire_employee_foundation.sql)
-- resolved "who is the signed-in employee" via `e.app_user_id = admin.fn_caller_user_id()` --
-- exactly the admin.app_user-mediated path the spec asks removed. Same signature, so CREATE OR
-- REPLACE reuses the existing object and its existing grant.
--
-- E.2: PART D's own comment on fn_provision_app_user_from_request admits admin.app_user.
-- auth_user_id is still null at the moment that function runs -- it is the provision-app-user Edge
-- Function, invoked later (at invitation time), that actually links it, via a direct
-- `.update({ auth_user_id })` on admin.app_user, not through any RPC. Nothing propagated that to
-- wfo.wfo_employee.auth_user_id, so an employee hired with a not-yet-activated login would stay
-- unresolvable through fn_current_employee_id/wfo_employee.auth_user_id even after activating.
-- A trigger is the one choke point that covers that Edge Function AND every other current or
-- future writer of admin.app_user.auth_user_id (create-app-user, signup-user, bootstrap-
-- administrator all set it too) without editing each one -- the same reasoning PART D used to
-- prefer fixing shared functions once over patching every caller.
-- ============================================================================================

create or replace function wfo.fn_current_employee_id()
returns uuid
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select e.employee_id
  from wfo.wfo_employee e
  where e.auth_user_id = auth.uid()
    and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated'
  order by e.created_at desc
  limit 1;
$function$;

create or replace function admin.fn_sync_employee_auth_user_id()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $$
begin
  if new.auth_user_id is not null then
    update wfo.wfo_employee
    set auth_user_id = new.auth_user_id
    where app_user_id = new.user_id
      and auth_user_id is distinct from new.auth_user_id;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_app_user_auth_user_id_sync on admin.app_user;
create trigger trg_app_user_auth_user_id_sync
after insert or update of auth_user_id on admin.app_user
for each row
execute function admin.fn_sync_employee_auth_user_id();

-- ============================================================================================
-- PART F: EVERY OTHER RAW WRITER (Phase 1.1). The Phase 1 draft made admin.user_role.auth_user_id and
-- admin.user_organization.auth_user_id NOT NULL but only updated the access-control RPCs. A search of
-- pg_proc (every non-system schema) for INSERT/UPDATE/DELETE on admin.user_role, admin.user_organization,
-- admin.user_context, admin.user_creation_request and wfo.wfo_employee found these further live writers,
-- each of which would have failed, or silently left the new column empty, the moment the constraints
-- applied:
--   fn_onboard_organization                  INSERT user_organization        (organization onboarding wizard)
--   fn_create_app_user_profile               INSERT user_organization        (create-app-user)
--   fn_complete_organization_onboarding      INSERT user_organization + user_role   (self-service signup)
--   fn_set_user_organization_membership_status INSERT user_organization      (membership management)
--   fn_sync_role_holders                     INSERT user_role                (role holder synchronisation)
--   fn_submit_user_creation_request_with_assignments  INSERT user_creation_request   (nullable parity)
--   wfo.fn_hire_employee                     INSERT wfo_employee             (nullable parity; login resolution)
-- Each function below is the LIVE definition, byte for byte, plus only the change marked with a
-- "20260930230000 (Phase 1.1)" comment. Every base body was verified against live md5 (see
-- supabase/audits/live_function_snapshot_20260930230000_2026-09-24.sql, Appendix A). The DELETE-only and
-- UPDATE-only writers (fn_cleanup_membership_access, fn_delete_organization_cascade,
-- fn_set_user_role_assignment_status, wfo.fn_update_my_profile_photo, ...) create no rows and are not
-- changed. NOT LIVE, so not changed: fn_bootstrap_register_administrator / fn_platform_initialized do not
-- exist in the live database (the bootstrap-administrator Edge Function calls RPCs that are absent).
-- ============================================================================================

-- admin.fn_onboard_organization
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

-- admin.fn_create_app_user_profile
CREATE OR REPLACE FUNCTION admin.fn_create_app_user_profile(p_auth_user_id uuid, p_organization_id bigint, p_email text, p_display_name text, p_first_name text DEFAULT NULL::text, p_last_name text DEFAULT NULL::text, p_role_id bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_actor_id   bigint;
  v_new_id     bigint;
  v_user_code  text;
  v_email      text := lower(btrim(p_email));
  v_assigned   jsonb := '{}'::jsonb;
begin
  -- ══ 1. THE ACTOR, FROM THE SESSION -- NEVER FROM AN ARGUMENT ═════════════
  v_actor_id := admin.fn_caller_user_id();
  if v_actor_id is null then
    raise exception 'No active app user found for the current session. This routine must be called with the acting administrator''s token, not a service key.';
  end if;

  -- ══ 2. ARGUMENTS ═════════════════════════════════════════════════════════
  if p_auth_user_id is null then
    raise exception 'A login identity is required. The Auth user must be created before this routine is called.';
  end if;
  if p_organization_id is null then
    raise exception 'An organization is required.';
  end if;
  if v_email is null or v_email = '' then
    raise exception 'An email address is required.';
  end if;
  if p_display_name is null or btrim(p_display_name) = '' then
    raise exception 'A display name is required.';
  end if;

  -- ══ 3. AUTHORIZE THE ACTOR IN THE TARGET ORGANIZATION ════════════════════
  -- The same oracle admin.app_user's own RLS insert policy uses, checked here so the refusal is
  -- a sentence rather than an opaque row-level-security violation.
  if not admin.fn_can_manage_user_organization(p_organization_id, 'CREATE') then
    raise exception 'You are not authorized to create app users in that organization.';
  end if;

  -- ══ 4. REFUSE A DUPLICATE BEFORE WRITING ANYTHING ════════════════════════
  -- ⚠️ LAYER 1 HAS ALREADY CREATED AN AUTH USER BY THIS POINT. Saying "that email is already in
  --    use" clearly here is what lets the Edge Function report the real outcome instead of
  --    leaving the caller to interpret a constraint violation.
  if exists (select 1 from admin.app_user where lower(email) = v_email) then
    raise exception 'An app user with the email % already exists.', v_email;
  end if;
  if exists (select 1 from admin.app_user where auth_user_id = p_auth_user_id) then
    raise exception 'That login identity is already linked to an app user.';
  end if;

  -- ══ 5. THE PROFILE ═══════════════════════════════════════════════════════
  -- ⚠️ user_code IS GENERATED HERE BECAUSE NOTHING ELSE GENERATES IT. Taking the sequence value
  --    first lets the code be derived from the id that is about to be used, in the USR000001
  --    format the existing seeded row already carries. user_id is an identity column declared
  --    BY DEFAULT, so supplying it explicitly is permitted.
  v_new_id := nextval(pg_get_serial_sequence('admin.app_user', 'user_id'));
  v_user_code := 'USR' || lpad(v_new_id::text, 6, '0');

  insert into admin.app_user (
    user_id, user_code, auth_user_id, organization_id,
    email, display_name, first_name, last_name,
    status, account_state, created_by_user_id, activated_at
  )
  values (
    v_new_id, v_user_code, p_auth_user_id, p_organization_id,
    v_email, btrim(p_display_name), nullif(btrim(coalesce(p_first_name, '')), ''), nullif(btrim(coalesce(p_last_name, '')), ''),
    true, 'ACTIVE', v_actor_id, now()
  );

  -- ══ 6. MEMBERSHIP ════════════════════════════════════════════════════════
  -- ⚠️ REQUIRED BEFORE fn_assign_access WILL DO ANYTHING. That routine refuses an ordinary role
  --    for a user who is not an active member of the organization -- so a create path that
  --    skipped this could never assign a role, which is exactly today's behaviour.
  -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED (p_auth_user_id -- the same value just written to
  --    app_user.auth_user_id above). Without it this INSERT violates the new NOT NULL and create-app-user
  --    fails after the Auth user was already minted.
  insert into admin.user_organization (user_id, auth_user_id, organization_id, status, is_primary)
  values (v_new_id, p_auth_user_id, p_organization_id, true, true);

  -- ══ 7. THE ROLE, THROUGH THE EXISTING ROUTINE ════════════════════════════
  -- Optional: a profile may legitimately be created before access is decided. When a role IS
  -- given, fn_assign_access owns every rule about what may be assigned and materializes the
  -- user_role interface rows -- none of which is reimplemented here.
  if p_role_id is not null then
    v_assigned := admin.fn_assign_access(array[v_new_id], array[p_organization_id], p_role_id);
  end if;

  return jsonb_build_object(
    'user_id',         v_new_id,
    'user_code',       v_user_code,
    'email',           v_email,
    'organization_id', p_organization_id,
    'role_id',         p_role_id,
    'access',          v_assigned
  );
end;
$function$;

-- admin.fn_complete_organization_onboarding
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

-- admin.fn_set_user_organization_membership_status
CREATE OR REPLACE FUNCTION admin.fn_set_user_organization_membership_status(p_user_id bigint, p_organization_id bigint, p_status boolean)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  if p_user_id is null or p_organization_id is null then raise exception 'User and organization are required.'; end if;
  if not admin.fn_can_manage_user_organization(p_organization_id, case when p_status then 'CREATE' else 'UPDATE' end) then
    raise exception 'You do not have permission to manage this organization membership.';
  end if;
  if not exists (select 1 from admin.app_user where user_id = p_user_id and status) then
    raise exception 'The selected app user is inactive or does not exist.';
  end if;
  if p_status then
    -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id ADDED, resolved from the target's admin.app_user row (the
    --    boundary translation of the frontend-supplied bigint -- identity resolution, not an authorization
    --    check). A profile with no linked login yields no row to insert; that is refused explicitly below
    --    instead of surfacing as a raw NOT NULL violation.
    insert into admin.user_organization (user_id, auth_user_id, organization_id, is_primary, status)
    select au.user_id, au.auth_user_id, p_organization_id, false, true
    from admin.app_user au
    where au.user_id = p_user_id and au.auth_user_id is not null
    on conflict (user_id, organization_id) do update set status = true;
    if not found then
      raise exception 'The selected app user has no linked login yet, so it cannot become a member of an organization until its invitation is accepted.';
    end if;
  else
    update admin.user_organization set status = false
    where user_id = p_user_id and organization_id = p_organization_id and status;
    -- A disabled organization cannot leave its cached roles active. This does not affect roles
    -- in the user's other organizations and therefore cannot globally disable a shared identity.
    update admin.user_role set status = false
    where user_id = p_user_id and organization_id = p_organization_id and status;
  end if;
end
$function$;

-- admin.fn_sync_role_holders
CREATE OR REPLACE FUNCTION admin.fn_sync_role_holders(p_role_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$

DECLARE
    v_caller_id bigint;

    v_role_code text;
    v_role_org_id bigint;

    v_added integer := 0;
    v_removed integer := 0;
    v_row_count integer;

    v_users_affected integer := 0;
    v_orgs_affected integer := 0;

    v_holder record;

BEGIN

    -- ================================================================
    -- 1. CALLER
    -- ================================================================

    -- ⚠️ 20260930230000 (Phase 1.1, D3/D4): the caller must be an ACTIVE ACCOUNT, not have a profile row.
    --    v_caller_id is a nullable compatibility value for user_role.assigned_by only.
    IF auth.uid() IS NULL OR NOT admin.fn_auth_user_is_active(auth.uid()) THEN
        RAISE EXCEPTION
            'No active account was found for the current session.';
    END IF;

    v_caller_id := admin.fn_legacy_user_id_for(auth.uid());


    -- ================================================================
    -- 2. ROLE
    -- ================================================================

    SELECT
        r.role_code,
        r.organization_id
    INTO
        v_role_code,
        v_role_org_id

    FROM admin.role r

    WHERE r.role_id = p_role_id
      AND r.status = true;


    IF NOT FOUND THEN
        RAISE EXCEPTION
            'Role % is unknown or inactive.',
            p_role_id;
    END IF;


    -- ================================================================
    -- 3. GLOBAL ADMIN MUST NEVER BE SYNCHRONIZED LIKE A NORMAL ROLE
    --
    -- ADMIN uses one deliberate DRUTHION_PLATFORM anchor.
    -- Expanding it into interface rows would undo Step 7C.
    -- ================================================================

    IF v_role_code = 'ADMIN' THEN

        IF NOT admin.fn_is_confirmed_administrator() THEN
            RAISE EXCEPTION
                'Only a confirmed System Administrator may manage ADMIN.';
        END IF;

        RAISE EXCEPTION
            'ADMIN is a global platform role and cannot be synchronized through fn_sync_role_holders().';

    END IF;


    -- ================================================================
    -- 4. COUNT CURRENT HOLDERS
    -- ================================================================

    SELECT
        count(DISTINCT ur.user_id),
        count(DISTINCT ur.organization_id)

    INTO
        v_users_affected,
        v_orgs_affected

    FROM admin.user_role ur

    WHERE ur.role_id = p_role_id
      AND ur.status = true;


    -- ================================================================
    -- 5. AUTHORIZATION
    --
    -- Platform Root:
    --     allowed globally.
    --
    -- Other callers:
    --     must have UPDATE permission in EVERY organization currently
    --     holding this role.
    -- ================================================================

    IF NOT admin.fn_is_confirmed_administrator() THEN

        IF EXISTS (

            SELECT 1

            FROM (
                SELECT DISTINCT ur.organization_id
                FROM admin.user_role ur
                WHERE ur.role_id = p_role_id
                  AND ur.status = true
            ) affected

            WHERE NOT (
                admin.fn_can_access_organization(
                    affected.organization_id
                )

                AND admin.fn_has_interface_privilege_in_org(
                    affected.organization_id,
                    ARRAY[
                        'ROLE_INTERFACES',
                        'ACCESS_ROLE_PERMISSIONS'
                    ],
                    'UPDATE'
                )
            )

        ) THEN

            RAISE EXCEPTION
                'You do not have permission to synchronize this role in every affected organization.';

        END IF;

    END IF;


    -- ================================================================
    -- 6. PROCESS EACH EXISTING HOLDER
    --
    -- A holder is represented by:
    --
    --     user_id + organization_id + role_id
    --
    -- For each holder we rebuild the materialized interface rows from
    -- the role definition, but ONLY where:
    --
    --   * user explicitly belongs to organization
    --   * role enabled for organization
    --   * application provisioned
    --   * role authorized for application
    --   * interface/module/application active and consistent
    -- ================================================================

    FOR v_holder IN

        SELECT DISTINCT
            ur.user_id,
            ur.auth_user_id,
            ur.organization_id

        FROM admin.user_role ur

        WHERE ur.role_id = p_role_id

    LOOP

        -- ------------------------------------------------------------
        -- If holder relationship itself is no longer valid, remove
        -- active materialized rows for that holder.
        -- ------------------------------------------------------------

        -- ⚠️ 20260930230000 (Phase 1.1, D4): holder must be an active ACCOUNT (Auth-side + the deny-only
        --    legacy deactivation flag), keyed on the Auth UUID the row already carries.
        IF NOT admin.fn_auth_user_is_active(v_holder.auth_user_id)

        OR NOT EXISTS (
            SELECT 1
            FROM admin.user_organization uo
            WHERE uo.user_id = v_holder.user_id
              AND uo.organization_id = v_holder.organization_id
              AND uo.status = true
        )

        OR NOT EXISTS (
            SELECT 1
            FROM admin.organization_role oro
            WHERE oro.organization_id = v_holder.organization_id
              AND oro.role_id = p_role_id
              AND oro.status = true
        )

        THEN

            DELETE FROM admin.user_role ur

            WHERE ur.user_id = v_holder.user_id
              AND ur.organization_id = v_holder.organization_id
              AND ur.role_id = p_role_id;

            GET DIAGNOSTICS
                v_row_count = ROW_COUNT;

            v_removed :=
                v_removed + v_row_count;

            CONTINUE;

        END IF;


        -- ============================================================
        -- 7. ADD MISSING VALID INTERFACES
        -- ============================================================

        -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id AND assigned_by_auth_user_id ADDED. This raw INSERT
        --    would have violated the new NOT NULL on admin.user_role.auth_user_id and broken role sync.
        INSERT INTO admin.user_role (
            user_id,
            auth_user_id,
            role_id,
            organization_id,
            application_id,
            module_id,
            interface_id,
            status,
            assigned_by,
            assigned_by_auth_user_id
        )

        SELECT
            v_holder.user_id,
            v_holder.auth_user_id,
            p_role_id,
            v_holder.organization_id,
            ai.application_id,
            ai.module_id,
            ai.interface_id,
            true,
            v_caller_id,
            auth.uid()

        FROM admin.role_interface_privilege rip

        JOIN admin.application_interface ai
          ON ai.interface_id = rip.interface_id
         AND ai.status = true

        JOIN admin.application_module am
          ON am.module_id = ai.module_id
         AND am.application_id = ai.application_id
         AND am.status = true

        JOIN admin.application a
          ON a.application_id = ai.application_id
         AND a.status = true

        JOIN admin.organization_application oa
          ON oa.organization_id =
             v_holder.organization_id
         AND oa.application_id =
             ai.application_id
         AND oa.status = true

        JOIN admin.role_application ra
          ON ra.role_id = p_role_id
         AND ra.application_id =
             ai.application_id
         AND ra.status = true

        WHERE rip.role_id = p_role_id
          AND rip.status = true
          AND rip.effect = 'ALLOW'

          AND admin.fn_is_valid_user_role_assignment(
              v_holder.user_id,
              p_role_id,
              v_holder.organization_id,
              ai.application_id,
              ai.module_id,
              ai.interface_id
          )

          AND NOT EXISTS (
              SELECT 1

              FROM admin.user_role existing

              WHERE existing.user_id =
                    v_holder.user_id

                AND existing.organization_id =
                    v_holder.organization_id

                AND existing.role_id =
                    p_role_id

                AND existing.interface_id =
                    ai.interface_id

                AND existing.status = true
          );


        GET DIAGNOSTICS
            v_row_count = ROW_COUNT;

        v_added :=
            v_added + v_row_count;


        -- ============================================================
        -- 8. REMOVE MATERIALIZED ROWS THAT ARE NO LONGER VALID
        --
        -- This handles:
        --   removed role grants
        --   disabled interfaces
        --   unprovisioned applications
        --   removed role_application
        --   mismatched application/module/interface data
        -- ============================================================

        DELETE FROM admin.user_role ur

        WHERE ur.user_id =
              v_holder.user_id

          AND ur.organization_id =
              v_holder.organization_id

          AND ur.role_id =
              p_role_id

          AND NOT admin.fn_is_valid_user_role_assignment(
              ur.user_id,
              ur.role_id,
              ur.organization_id,
              ur.application_id,
              ur.module_id,
              ur.interface_id
          );


        GET DIAGNOSTICS
            v_row_count = ROW_COUNT;

        v_removed :=
            v_removed + v_row_count;

    END LOOP;


    -- ================================================================
    -- 9. RETURN
    -- ================================================================

    RETURN jsonb_build_object(
        'role_id',
        p_role_id,

        'rows_added',
        v_added,

        'rows_removed',
        v_removed,

        'users_affected',
        COALESCE(v_users_affected, 0),

        'organizations_affected',
        COALESCE(v_orgs_affected, 0)
    );

END;
$function$;

-- admin.fn_submit_user_creation_request_with_assignments
CREATE OR REPLACE FUNCTION admin.fn_submit_user_creation_request_with_assignments(p_first_name text, p_last_name text, p_display_name text, p_personal_email text, p_work_email text, p_phone text, p_address text, p_manager_user_id bigint, p_requested_start_date date, p_assignments jsonb)
 RETURNS admin.user_creation_request
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'admin', 'pg_temp'
AS $function$
declare
  v_caller_user_id bigint;
  v_request admin.user_creation_request;
  v_assignment record;
  v_first_assignment record;
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.';
  end if;
  v_caller_user_id := admin.fn_caller_user_id();
  if v_caller_user_id is null then
    raise exception 'No active app user found for the caller.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' or coalesce(btrim(p_last_name), '') = ''
     or coalesce(btrim(p_display_name), '') = '' or coalesce(btrim(p_personal_email), '') = '' then
    raise exception 'First name, last name, display name, and personal email are required.';
  end if;
  if jsonb_typeof(p_assignments) <> 'array' or jsonb_array_length(p_assignments) = 0 then
    raise exception 'At least one organization/application/role assignment is required.';
  end if;

  select a.organization_id, a.application_id, a.role_id
    into v_first_assignment
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  limit 1;
  if v_first_assignment.organization_id is null or v_first_assignment.application_id is null or v_first_assignment.role_id is null then
    raise exception 'Every requested assignment must include an organization, application, and role.';
  end if;

  if exists (
    select 1
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
    group by a.organization_id, a.application_id, a.role_id
    having count(*) > 1
  ) then
    raise exception 'Duplicate organization/application/role assignments are not allowed.';
  end if;

  for v_assignment in
    select a.organization_id, a.application_id, a.role_id
    from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint)
  loop
    if v_assignment.organization_id is null or v_assignment.application_id is null or v_assignment.role_id is null then
      raise exception 'Every requested assignment must include an organization, application, and role.';
    end if;
    if not exists (
      select 1 from admin.fn_authorized_organizations() s
      where s.organization_id = v_assignment.organization_id
    ) or not admin.fn_has_interface_privilege_in_org(v_assignment.organization_id, array['USER_CREATION_REQUESTS'], 'CREATE') then
      raise exception 'You do not have permission to submit a user creation request for the selected organization.';
    end if;
    if not admin.fn_effective_organization_application(v_assignment.organization_id, v_assignment.application_id) then
      raise exception 'The selected application is not effectively provisioned to the selected organization.';
    end if;
    if not exists (
      select 1 from admin.role r
      where r.role_id = v_assignment.role_id
        and r.status = true
        and r.role_code <> 'ADMIN'
        and (r.organization_id is null or r.organization_id = v_assignment.organization_id)
        and (r.application_id is null or r.application_id = v_assignment.application_id)
    ) then
      raise exception 'The selected role is not assignable in the selected organization and application.';
    end if;
  end loop;

  if p_manager_user_id is not null and not exists (
    select 1
    from admin.user_organization m
    where m.user_id = p_manager_user_id
      and m.organization_id = v_first_assignment.organization_id
      and m.status = true
  ) then
    raise exception 'The selected manager is not active in the requested organization.';
  end if;

  if exists (
    select 1 from admin.user_creation_request r
    where r.requested_organization_id = v_first_assignment.organization_id
      and lower(btrim(r.personal_email)) = lower(btrim(p_personal_email))
      and r.status not in ('Rejected', 'Retired', 'Activated')
  ) then
    raise exception 'There is already an open user creation request for this email in the selected organization.';
  end if;

  insert into admin.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status,
    requested_by_auth_user_id, manager_auth_user_id
  ) values (
    v_first_assignment.organization_id, v_first_assignment.application_id, v_first_assignment.role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted',
    -- ⚠️ 20260930230000 (Phase 1.1): dual-write parity with fn_submit_user_creation_request (PART D).
    auth.uid(),
    (select au.auth_user_id from admin.app_user au where au.user_id = p_manager_user_id)
  ) returning * into v_request;

  insert into admin.user_creation_request_assignment (
    user_creation_request_id, organization_id, application_id, role_id, status
  )
  select v_request.user_creation_request_id, a.organization_id, a.application_id, a.role_id, true
  from jsonb_to_recordset(p_assignments) as a(organization_id bigint, application_id bigint, role_id bigint);

  insert into admin.user_creation_request_status_history (
    user_creation_request_id, previous_status, next_status, changed_by_user_id, changed_at
  ) values (
    v_request.user_creation_request_id, null, 'Submitted', v_caller_user_id, now()
  );

  return v_request;
end
$function$;

-- wfo.fn_hire_employee
CREATE OR REPLACE FUNCTION wfo.fn_hire_employee(p_payload jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_app_user_id bigint := nullif(p_payload ->> 'app_user_id', '')::bigint;
  v_personal jsonb := p_payload -> 'personal';
  v_contact jsonb := p_payload -> 'contact';
  v_address jsonb := p_payload -> 'address';
  v_compensation jsonb := p_payload -> 'compensation';
begin
  if v_org is null then
    raise exception 'No active organization for this session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    raise exception 'Not authorized to create an employee in this organization.' using errcode = '42501';
  end if;
  if coalesce(p_payload ->> 'first_name', '') = '' or coalesce(p_payload ->> 'last_name', '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'work_email', '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'hire_date', '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;

  -- "Convert App User to Employee": the App User must belong to THIS organization (never trust
  -- the browser beyond the id itself) and must not already be the current employment of someone
  -- else here -- the partial unique index (organization_id, app_user_id) where not terminated is
  -- the final backstop, this is the friendly pre-check.
  if v_app_user_id is not null then
    if not exists (select 1 from admin.user_organization uo where uo.user_id = v_app_user_id and uo.organization_id = v_org and uo.status) then
      raise exception 'That app user does not belong to this organization.' using errcode = '42501';
    end if;
    if exists (select 1 from wfo.wfo_employee e where e.app_user_id = v_app_user_id and e.organization_id = v_org and e.employment_status <> 'terminated') then
      raise exception 'That app user is already linked to a current employee in this organization.' using errcode = '23505';
    end if;
  end if;

  insert into wfo.wfo_employee (
    organization_id, app_user_id, auth_user_id, first_name, middle_name, last_name, preferred_name, work_email, work_phone,
    title, department_id, job_id, manager_employee_id, employment_type, employment_status,
    hire_date, last_working_date, work_location, previous_employee_id
  ) values (
    v_org, v_app_user_id,
    -- ⚠️ 20260930230000 (Phase 1.1): auth_user_id written with app_user_id, from the same profile row.
    --    wfo.fn_current_employee_id now resolves the signed-in employee by auth_user_id, so an employee
    --    hired "as an existing app user" would otherwise be unresolvable until something else back-filled it.
    --    Null when no app user is linked (a legitimate no-login employee).
    (select au.auth_user_id from admin.app_user au where au.user_id = v_app_user_id),
    p_payload ->> 'first_name', p_payload ->> 'middle_name', p_payload ->> 'last_name', p_payload ->> 'preferred_name',
    p_payload ->> 'work_email', p_payload ->> 'work_phone',
    p_payload ->> 'title',
    nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, nullif(p_payload ->> 'manager_employee_id', '')::uuid,
    coalesce(p_payload ->> 'employment_type', 'employee'), coalesce(p_payload ->> 'employee_status', 'active'),
    (p_payload ->> 'hire_date')::date, nullif(p_payload ->> 'last_working_date', '')::date, p_payload ->> 'work_location',
    nullif(p_payload ->> 'previous_employee_id', '')::uuid
  ) returning employee_id into v_employee_id;

  if nullif(p_payload ->> 'department_id', '') is not null or nullif(p_payload ->> 'job_id', '') is not null then
    insert into wfo.wfo_employee_job_history (organization_id, employee_id, department_id, job_id, effective_from, change_reason)
    values (v_org, v_employee_id, nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;
  if nullif(p_payload ->> 'manager_employee_id', '') is not null then
    insert into wfo.wfo_employee_manager_history (organization_id, employee_id, manager_employee_id, effective_from, change_reason)
    values (v_org, v_employee_id, (p_payload ->> 'manager_employee_id')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;

  if v_personal is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_PERSONAL']::text[], 'CREATE') then
    insert into wfo.wfo_employee_personal (organization_id, employee_id, date_of_birth, gender, marital_status, nationality, personal_email, personal_phone)
    values (v_org, v_employee_id, nullif(v_personal ->> 'date_of_birth', '')::date, v_personal ->> 'gender', v_personal ->> 'marital_status', v_personal ->> 'nationality', v_personal ->> 'personal_email', v_personal ->> 'personal_phone');
  end if;

  if v_contact is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary)
    values (v_org, v_employee_id, coalesce(v_contact ->> 'contact_type', 'phone'), coalesce(v_contact ->> 'contact_usage', 'personal'), v_contact ->> 'contact_value', true);
  end if;

  if v_address is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, address_line2, city_name, state_id, postal_code, country_id, is_primary)
    values (v_org, v_employee_id, coalesce(v_address ->> 'address_type', 'home'), v_address ->> 'address_line1', v_address ->> 'address_line2', v_address ->> 'city_name', nullif(v_address ->> 'state_id', '')::bigint, v_address ->> 'postal_code', nullif(v_address ->> 'country_id', '')::bigint, true);
  end if;

  if v_compensation is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE') then
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason)
    values (v_org, v_employee_id, coalesce(v_compensation ->> 'compensation_type', 'base_salary'), (v_compensation ->> 'amount')::numeric, coalesce(v_compensation ->> 'currency_code', 'USD'), (p_payload ->> 'hire_date')::date, 'hire');
  end if;

  return v_employee_id;
end;
$function$;

-- ============================================================================================
-- PART G: PAIR INTEGRITY AND EXECUTE PRIVILEGES (Phase 1.1)
-- ============================================================================================

-- G.1 admin.fn_assert_identity_pair: VALIDATE-ONLY. It never populates anything -- every writer above
-- writes both halves itself -- it only refuses a row whose (user_id, auth_user_id) does not match the
-- one-to-one admin.app_user mapping. That is the guarantee that the legacy columns (still read by the
-- legacy-keyed RLS policies and resolvers) and the Auth UUID (authoritative for this file's functions)
-- can never disagree, including for a raw writer written after this migration. Created AFTER every
-- backfill above, so it never sees the backfill's own updates.
create or replace function admin.fn_assert_identity_pair()
returns trigger
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
begin
  if new.auth_user_id is distinct from (select au.auth_user_id from admin.app_user au where au.user_id = new.user_id) then
    raise exception 'Identity mismatch on %.%: user_id % does not map to auth_user_id %. Every writer must dual-write the legacy user_id and its Auth UUID from the same admin.app_user row.',
      tg_table_schema, tg_table_name, new.user_id, new.auth_user_id
      using errcode = '23514';
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_assert_identity_pair on admin.user_role;
create trigger trg_assert_identity_pair
  before insert or update of user_id, auth_user_id on admin.user_role
  for each row execute function admin.fn_assert_identity_pair();

drop trigger if exists trg_assert_identity_pair on admin.user_organization;
create trigger trg_assert_identity_pair
  before insert or update of user_id, auth_user_id on admin.user_organization
  for each row execute function admin.fn_assert_identity_pair();

drop trigger if exists trg_assert_identity_pair on admin.user_context;
create trigger trg_assert_identity_pair
  before insert or update of user_id, auth_user_id on admin.user_context
  for each row execute function admin.fn_assert_identity_pair();

-- G.2 EXPLICIT REVOKE/GRANT for every function this migration introduces. Postgres grants EXECUTE to
-- PUBLIC on a new function unless told otherwise, and schema admin is USAGE-granted to anon and
-- authenticated, so a helper left as-is would be callable through the Data API by anyone: e.g. an
-- "is this uuid a platform administrator" oracle (fn_user_holds_admin_role(uuid)) or a uuid-to-legacy-id
-- lookup (fn_legacy_user_id_for). Every one of these is called only from SECURITY DEFINER function bodies
-- or triggers, which run as their owner (postgres); a trigger function is checked for EXECUTE at CREATE
-- TRIGGER time only. Pattern follows admin.fn_effective_interface_privileges(bigint, bigint), which is
-- postgres-only live ({postgres=X/postgres}).
revoke all on function admin.fn_auth_user_is_active(uuid)                        from public, anon, authenticated, service_role;
revoke all on function admin.fn_user_holds_admin_role(uuid)                      from public, anon, authenticated, service_role;
revoke all on function admin.fn_effective_interface_privileges(uuid, bigint)     from public, anon, authenticated, service_role;
revoke all on function admin.fn_legacy_user_id_for(uuid)                         from public, anon, authenticated, service_role;
revoke all on function admin.fn_sync_employee_auth_user_id()                     from public, anon, authenticated, service_role;
revoke all on function admin.fn_assert_identity_pair()                           from public, anon, authenticated, service_role;
grant  execute on function admin.fn_auth_user_is_active(uuid)                    to postgres;
grant  execute on function admin.fn_user_holds_admin_role(uuid)                  to postgres;
grant  execute on function admin.fn_effective_interface_privileges(uuid, bigint) to postgres;
grant  execute on function admin.fn_legacy_user_id_for(uuid)                     to postgres;
grant  execute on function admin.fn_sync_employee_auth_user_id()                 to postgres;
grant  execute on function admin.fn_assert_identity_pair()                       to postgres;

-- fn_grant_application_admin_access_core: live PUBLIC EXECUTE closed (see its comment above). Its only
-- legitimate callers -- fn_grant_application_admin_access (the authenticated entry point),
-- fn_provision_organization and fn_onboard_organization -- are SECURITY DEFINER functions owned by
-- postgres. The client-facing wrapper keeps its own grant to authenticated (20260930220000).
revoke all on function admin.fn_grant_application_admin_access_core(bigint, bigint) from public, anon, authenticated, service_role;
grant  execute on function admin.fn_grant_application_admin_access_core(bigint, bigint) to postgres;

-- G.3 POST-CONDITIONS. This migration verifies its own guarantees inside its own transaction and rolls
-- itself back if any is false, so a partial hardening can never be committed silently.
do $$
declare
  v_bad bigint;
  v_role text;
  v_fn text;
begin
  select count(*) into v_bad from admin.user_role ur join admin.app_user au on au.user_id = ur.user_id
   where ur.auth_user_id is distinct from au.auth_user_id;
  if v_bad > 0 then raise exception 'Post-condition failed: % admin.user_role row(s) whose auth_user_id does not match admin.app_user.', v_bad; end if;

  select count(*) into v_bad from admin.user_organization uo join admin.app_user au on au.user_id = uo.user_id
   where uo.auth_user_id is distinct from au.auth_user_id;
  if v_bad > 0 then raise exception 'Post-condition failed: % admin.user_organization row(s) whose auth_user_id does not match admin.app_user.', v_bad; end if;

  select count(*) into v_bad from admin.user_context uc join admin.app_user au on au.user_id = uc.user_id
   where uc.auth_user_id is distinct from au.auth_user_id;
  if v_bad > 0 then raise exception 'Post-condition failed: % admin.user_context row(s) whose auth_user_id does not match admin.app_user.', v_bad; end if;

  foreach v_fn in array array[
    'admin.fn_auth_user_is_active(uuid)', 'admin.fn_user_holds_admin_role(uuid)',
    'admin.fn_effective_interface_privileges(uuid,bigint)', 'admin.fn_legacy_user_id_for(uuid)',
    'admin.fn_sync_employee_auth_user_id()', 'admin.fn_assert_identity_pair()',
    'admin.fn_grant_application_admin_access_core(bigint,bigint)'
  ] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn::regprocedure, 'EXECUTE') then
        raise exception 'Post-condition failed: role % can still EXECUTE %.', v_role, v_fn;
      end if;
    end loop;
  end loop;

  -- The trg_validate_user_organization_primary drain (added after a live 55006 failure): proves the deferred constraint trigger actually
  -- ran and validated every backfilled row BEFORE the column was tightened, not that the column merely ended up NOT NULL by some other
  -- path. The column check alone is the live, behavioural half; ALTER COLUMN ... SET NOT NULL could only have succeeded at all if the
  -- drain ran first, since a still-pending trigger event on this table makes that exact ALTER raise 55006 -- this is what a live run of
  -- this migration failed with before the drain was added, and it is the exact failure this check exists to catch a regression of.
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'user_organization' and column_name = 'auth_user_id' and is_nullable = 'YES'
  ) then
    raise exception 'Post-condition failed: admin.user_organization.auth_user_id is still nullable (SET NOT NULL did not take effect).';
  end if;
end $$;

commit;

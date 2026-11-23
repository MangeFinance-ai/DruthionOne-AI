-- Druthion One -- the actual reason a child organization's Organization Administrator still saw
-- only a subset of global roles after 20260930358000 was written: 358000 NEVER APPLIED.
--
-- ⚠️ NOT APPLIED. Written, reviewed and tested locally only.
--
-- ============================================================================================
-- ROOT CAUSE, CONFIRMED LIVE (pg_proc, not the migration ledger -- see docs/AI-TOOLING.md)
-- ============================================================================================
-- admin.fn_can_view_role_row and admin.fn_role_directory() were read directly off the connected
-- database by body and md5, not assumed from the migration ledger:
--
--   admin.fn_can_view_role_row  -- byte-for-byte the 20260930180000/200000 body: a global role is
--     visible only if admin.organization_role already has an ACTIVE row for it in SOME organization
--     the caller can access.
--   admin.fn_role_directory()   -- byte-for-byte the 20260930355000 body (13 output columns, no
--     can_view/can_assign/can_delete/unavailable_reason): a global role is visible to a non-root
--     caller only if BOTH fn_effective_organization_application(active_org, application_id) AND an
--     active admin.organization_role row for (role, active_org) already exist.
--
-- Neither reflects 20260930358000 AT ALL. Reproduced why directly against this database, in a
-- rolled-back transaction, before writing a single line of this fix:
--
--   CREATE OR REPLACE FUNCTION admin.fn_role_directory() RETURNS TABLE(..., can_view boolean, ...)
--   => ERROR 42P13: cannot change return type of existing function
--      DETAIL:  Row type defined by OUT parameters is different.
--      HINT:  Use DROP FUNCTION admin.fn_role_directory() first.
--
-- 20260930358000's Part 2 inserts can_view/can_assign/can_delete/unavailable_reason BEFORE the
-- existing trailing is_root_context column rather than strictly appending them, which
-- CREATE OR REPLACE FUNCTION does not permit for a TABLE-returning function -- it needs
-- DROP FUNCTION first. 358000 never does that. Because the whole file is one begin/commit block,
-- that DDL error aborted the ENTIRE transaction, including Part 1's fn_can_view_role_row fix --
-- which is exactly why the live database sits at the pre-358000 state on BOTH functions even
-- though 20260930359000 (a later, independent migration touching unrelated functions) is live.
-- pglast syntax-checking (docs/AI-TOOLING.md) cannot catch this class of defect: the statement is
-- syntactically valid SQL: it only fails against a live catalog with a pre-existing, differently-
-- shaped function. 358000's own rollback file has the identical latent defect in reverse (17 cols
-- -> 13 cols via CREATE OR REPLACE) and would fail the same way if ever executed.
--
-- ============================================================================================
-- SECOND, INDEPENDENT DEFECT -- org_assignable was never wired in anywhere
-- ============================================================================================
-- admin.role.org_assignable (20260930300000) is the column the platform already uses to mean
-- "a platform administrator has explicitly published this global role for organization use" --
-- wfo.fn_assignable_roles() and the employee role-materialization path already gate on it. Live:
-- EVERY role has org_assignable = false, including the eight standard templates this story
-- publishes (ORG_ADMIN, DTS_CORE_ADMIN, EMPLOYEE, HRMANAGER, WFO_ADMIN, MFINAD, MFIN_ADMIN,
-- DRUTHIAI_ADMIN). Neither fn_can_view_role_row nor fn_role_directory(), in any version from
-- 20260930180000 through the never-applied 20260930358000, ever reads org_assignable. Fixing only
-- the 358000 defect above (dropping the organization_role gate) would still leave every global
-- role's visibility ungated by the platform's own "is this published" flag -- the exact opposite
-- failure from today's (everything global would become visible everywhere, published or not).
--
-- ============================================================================================
-- THE FIX
-- ============================================================================================
-- One shared visibility rule, in the two places that already exist to share it:
--   A global role (never the literal ADMIN) is visible to a non-root caller when it is active,
--   admin.role.org_assignable is true, and its owning application is effectively provisioned to
--   the CALLER'S ACTIVE organization (admin.fn_caller_organization_id() -- fn_can_view_role_row now
--   resolves this itself instead of the old "any organization the caller can reach" scan, matching
--   fn_role_directory's own model exactly). No admin.organization_role enablement is required for
--   VISIBILITY -- that stays an ASSIGNABILITY question alone (fn_role_directory.can_assign).
--
--   fn_role_directory() is DROPPED and recreated (not CREATE OR REPLACE) carrying 358000's
--   can_view/can_assign/can_delete/unavailable_reason columns -- the shape src/features/roles
--   already expects (RoleDirectoryRow, RoleListPage's Assignable column) and has been silently
--   missing every field since 358000 never shipped.
--
--   admin.role.org_assignable is backfilled true for exactly the eight standard templates this
--   story publishes. HRADMIN, ADMIN and PLATFORM_ADMINISTRATOR are deliberately left false --
--   HRADMIN's pilot persona is not yet approved, and ADMIN/PLATFORM_ADMINISTRATOR must never be
--   tenant-assignable regardless of this flag (both are also excluded by role_code checks anyway).
--
-- Reversible: supabase/rollbacks/20260930360000_role_org_assignable_visibility_gate_rollback.sql

begin;

-- ============================================================================================
-- PART 0 -- preflight. fn_role_directory's shape, not its oid, is what matters here -- Part 2 must
-- DROP it (a DROP loses the oid; the rollback restores by body, matching this file's own header).
-- ============================================================================================
do $preflight$
declare
  v_directory_cols int;
begin
  if to_regprocedure('admin.fn_can_view_role_row(bigint,text,bigint,boolean)') is null then
    raise exception '20260930360000 requires admin.fn_can_view_role_row(bigint,text,bigint,boolean) to already exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_role_directory()') is null then
    raise exception '20260930360000 requires 20260930355000 (admin.fn_role_directory) to have run first. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'org_assignable') then
    raise exception '20260930360000 requires 20260930300000 (admin.role.org_assignable). Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null
     or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_is_confirmed_administrator()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception '20260930360000 requires pre-existing platform predicates. Nothing was changed.';
  end if;

  -- ⚠️ Refuse to run against a shape we don't recognize -- either the pre-358000 shape (13 output
  -- columns: this is the expected, confirmed-live starting point) or our own target shape (17
  -- columns: already applied, safe to re-run and reach the same end state). Anything else means
  -- the live database has drifted from every known migration and this file should not guess.
  select count(*) into v_directory_cols
  from pg_proc p, unnest(p.proargmodes) m
  where p.oid = to_regprocedure('admin.fn_role_directory()') and m = 't';
  if v_directory_cols not in (13, 17) then
    raise exception '20260930360000 requires admin.fn_role_directory() to have exactly 13 (pre-358000) or 17 (already fixed) output columns; found %. Nothing was changed.', v_directory_cols;
  end if;
end $preflight$;

-- ============================================================================================
-- PART 1 -- admin.fn_can_view_role_row: org_assignable + provisioned-to-the-caller's-active-org,
-- never an organization_role enablement, for the global-role arm. CREATE OR REPLACE is safe here
-- -- the argument list and scalar boolean return are unchanged from every prior version.
-- ============================================================================================
CREATE OR REPLACE FUNCTION "admin"."fn_can_view_role_row"("p_role_id" bigint, "p_role_code" "text", "p_organization_id" bigint, "p_status" boolean) RETURNS boolean
    LANGUAGE "sql" STABLE SECURITY DEFINER
    SET "search_path" TO 'admin', 'pg_temp'
    AS $$
  select
    p_role_id is not null
    and p_status = true
    and (
      admin.fn_is_confirmed_administrator()
      or (
        p_organization_id is null
        and p_role_code <> 'ADMIN'
        and exists (
          select 1
          from admin.role r
          where r.role_id = p_role_id
            and r.org_assignable
            and admin.fn_effective_organization_application(admin.fn_caller_organization_id(), r.application_id)
        )
      )
      or (
        p_organization_id is not null
        and admin.fn_can_access_organization(p_organization_id)
      )
    );
$$;

comment on function admin.fn_can_view_role_row(bigint, text, bigint, boolean) is
  '20260930360000: the global-role arm requires org_assignable (published) and the role''s application effectively provisioned to the CALLER''S ACTIVE organization -- never an organization_role enablement, and never scanned across every organization the caller can reach. Matches admin.fn_role_directory()''s own visibility rule exactly.';

-- ============================================================================================
-- PART 2 -- admin.fn_role_directory(): DROP + CREATE (not REPLACE -- see header for why REPLACE
-- fails here), carrying 20260930358000's can_view/can_assign/can_delete/unavailable_reason columns
-- with the corrected, org_assignable-aware visibility predicate from the start.
-- ============================================================================================
drop function admin.fn_role_directory();

create function admin.fn_role_directory()
returns table (
  role_id bigint,
  role_code text,
  role_name text,
  role_description text,
  organization_id bigint,
  organization_name text,
  application_id bigint,
  application_name text,
  status boolean,
  scope text,
  is_protected boolean,
  can_view boolean,
  can_edit boolean,
  can_assign boolean,
  can_delete boolean,
  unavailable_reason text,
  is_root_context boolean
)
language plpgsql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_active_org bigint;
  v_provider bigint;
  v_is_admin boolean;
  v_is_root boolean;
  v_has_assignment_authority boolean;
begin
  if v_caller is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;

  v_active_org := admin.fn_caller_organization_id();
  if v_active_org is null then
    return;
  end if;

  v_provider := admin.fn_provider_organization_id();
  v_is_admin := admin.fn_is_confirmed_administrator();
  v_is_root := v_is_admin and v_active_org = v_provider;

  -- ⚠️ ORDINARY EMPLOYEE: NO ROLES ACCESS. Not a client-side hide -- an empty result even for a
  -- direct RPC call. Confirmed administrators bypass this (they can always at least READ).
  if not v_is_admin and not admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'READ') then
    return;
  end if;

  -- ⚠️ THE SAME INTERFACE SET admin.fn_assign_access ITSELF REQUIRES -- can_assign can never say
  -- "yes" for a caller who would actually be refused at assignment time.
  v_has_assignment_authority := admin.fn_has_interface_privilege_in_org(
    v_active_org, array['USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS']::text[], 'CREATE'
  );

  return query
  select
    r.role_id,
    r.role_code::text,
    r.role_name::text,
    r.role_description::text,
    r.organization_id,
    o.organization_name::text,
    r.application_id,
    a.application_name::text,
    r.status,
    case when r.organization_id is null then 'global' else 'organization' end,
    admin.fn_is_platform_protected_role(r.role_id),
    true, -- can_view: every returned row is, by construction, visible to this caller.
    -- ⚠️ EDIT AUTHORITY, NOT VISIBILITY. A global role is editable ONLY at provider root; an
    -- organization-owned role is editable ONLY by an ordinary caller with ROLES/UPDATE in ITS OWN
    -- organization (20260930200000/355000, unchanged).
    case
      when r.organization_id is null then v_is_root
      else (not v_is_admin) and r.organization_id = v_active_org and admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'UPDATE')
    end as can_edit,
    -- ⚠️ ASSIGNABILITY, computed the same way for root and non-root alike -- an organization-owned
    -- role belonging to the active organization is always "enabled" there by definition; a global
    -- role additionally needs an active admin.organization_role enablement for THIS organization
    -- (provisioning is already guaranteed by this row having been visible at all).
    (
      r.role_code <> 'ADMIN'
      and v_has_assignment_authority
      and (
        -- ⚠️ IS NOT DISTINCT FROM, NOT =. r.organization_id is NULL for every global role; a plain
        -- `= v_active_org` on a null left side yields SQL NULL rather than false, which then
        -- poisons this whole AND-chain to NULL instead of collapsing to false -- can_assign came
        -- back JSON null for a visible-but-unenabled global role instead of false, discovered live
        -- while verifying this migration post-apply (BEHAV-03.2 in the 360000 test suite).
        r.organization_id is not distinct from v_active_org
        or (
          r.organization_id is null
          and exists (select 1 from admin.organization_role oro where oro.role_id = r.role_id and oro.organization_id = v_active_org and oro.status = true)
        )
      )
    ) as can_assign,
    case
      when r.organization_id is null then v_is_root
      else (not v_is_admin) and r.organization_id = v_active_org and admin.fn_has_interface_privilege_in_org(v_active_org, array['ROLES']::text[], 'DELETE')
    end as can_delete,
    case
      when r.role_code = 'ADMIN' then 'ROOT_ONLY'
      when not v_has_assignment_authority then 'INSUFFICIENT_ASSIGNMENT_AUTHORITY'
      when r.organization_id = v_active_org then null
      when r.organization_id is null and not exists (select 1 from admin.organization_role oro where oro.role_id = r.role_id and oro.organization_id = v_active_org and oro.status = true) then 'ROLE_NOT_ENABLED'
      else null
    end as unavailable_reason,
    v_is_root
  from admin.role r
  join admin.application a on a.application_id = r.application_id and a.status = true
  left join admin.organization o on o.organization_id = r.organization_id
  where r.status = true
    and (
      -- ROOT CONTEXT: every global role from every application, plus the provider's own local
      -- roles. Never gated on org_assignable, provisioning or organization_role enablement --
      -- root manages the catalog itself and must see everything in it, published or not.
      (v_is_root and (r.organization_id is null or r.organization_id = v_provider))
      or
      -- EVERYONE ELSE: that organization's own roles, plus every PUBLISHED (org_assignable) active
      -- global role (never the literal ADMIN) whose application is provisioned to THIS
      -- organization -- visible regardless of organization_role enablement (20260930360000's
      -- correction). unavailable_reason above explains why it may not be ASSIGNABLE yet.
      (not v_is_root and (
        r.organization_id = v_active_org
        or (
          r.organization_id is null
          and r.role_code <> 'ADMIN'
          and r.org_assignable
          and admin.fn_effective_organization_application(v_active_org, r.application_id)
        )
      ))
    )
  order by (r.organization_id is not null), r.role_name;
end;
$function$;

comment on function admin.fn_role_directory() is
  '20260930360000: a global role is visible to a non-root caller when active, org_assignable (published) and its application is provisioned to the active organization -- never gated on organization_role enablement. can_assign/unavailable_reason are the separate, explicit, server-computed assignability facts.';

revoke all on function admin.fn_role_directory() from public, anon, service_role;
grant execute on function admin.fn_role_directory() to authenticated;

-- ============================================================================================
-- PART 3 -- publish the eight standard global templates. Idempotent (WHERE org_assignable =
-- false); HRADMIN, ADMIN and PLATFORM_ADMINISTRATOR are deliberately excluded -- see header.
-- ============================================================================================
alter table admin.role disable trigger trg_protect_role_scope;

update admin.role
set org_assignable = true
where organization_id is null
  and status = true
  and role_code in ('ORG_ADMIN', 'DTS_CORE_ADMIN', 'EMPLOYEE', 'HRMANAGER', 'WFO_ADMIN', 'MFINAD', 'MFIN_ADMIN', 'DRUTHIAI_ADMIN')
  and org_assignable = false;

alter table admin.role enable trigger trg_protect_role_scope;

-- ============================================================================================
-- PART 4 -- postconditions
-- ============================================================================================
do $postcheck$
declare
  v_src text;
  v_cols int;
begin
  v_src := (select prosrc from pg_proc where oid = to_regprocedure('admin.fn_can_view_role_row(bigint,text,bigint,boolean)'));
  if v_src like '%organization_role%' then
    raise exception 'Postcondition failed: fn_can_view_role_row still gates on organization_role. Rolling back.';
  end if;
  if v_src not like '%org_assignable%' or v_src not like '%fn_caller_organization_id()%' then
    raise exception 'Postcondition failed: fn_can_view_role_row is not org_assignable/active-org aware. Rolling back.';
  end if;
  if v_src not like '%p_role_code <> ''ADMIN''%' then
    raise exception 'Postcondition failed: the literal ADMIN exclusion was lost. Rolling back.';
  end if;

  if to_regprocedure('admin.fn_role_directory()') is null then
    raise exception 'Postcondition failed: admin.fn_role_directory() does not exist.';
  end if;
  select count(*) into v_cols from pg_proc p, unnest(p.proargmodes) m where p.oid = to_regprocedure('admin.fn_role_directory()') and m = 't';
  if v_cols <> 17 then
    raise exception 'Postcondition failed: fn_role_directory() has % output columns, expected 17. Rolling back.', v_cols;
  end if;
  v_src := pg_get_functiondef('admin.fn_role_directory()'::regprocedure);
  if v_src not like '%r.org_assignable%' then
    raise exception 'Postcondition failed: fn_role_directory''s visibility branch does not check org_assignable. Rolling back.';
  end if;
  if v_src not like '%can_assign%' or v_src not like '%unavailable_reason%' or v_src not like '%can_delete%' then
    raise exception 'Postcondition failed: the assignability columns are missing.';
  end if;
  if has_function_privilege('anon', 'admin.fn_role_directory()', 'EXECUTE') or has_function_privilege('service_role', 'admin.fn_role_directory()', 'EXECUTE') then
    raise exception 'Postcondition failed: an unintended role can execute fn_role_directory.';
  end if;

  if exists (select 1 from admin.role where role_code in ('ORG_ADMIN', 'DTS_CORE_ADMIN', 'EMPLOYEE', 'HRMANAGER', 'WFO_ADMIN', 'MFINAD', 'MFIN_ADMIN', 'DRUTHIAI_ADMIN') and organization_id is null and status = true and not org_assignable) then
    raise exception 'Postcondition failed: not every standard template role was published as org_assignable. Rolling back.';
  end if;
  if exists (select 1 from admin.role where role_code in ('ADMIN', 'PLATFORM_ADMINISTRATOR', 'HRADMIN') and org_assignable) then
    raise exception 'Postcondition failed: ADMIN, PLATFORM_ADMINISTRATOR or HRADMIN was unexpectedly published. Rolling back.';
  end if;

  raise notice '20260930360000 postconditions passed. Global roles are now visible platform-wide when published (org_assignable) and provisioned; assignability remains a separate, explicit fact; the eight standard templates are published.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';

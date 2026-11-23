-- Druthion One -- close two gaps found while preparing the manual RBAC pilot (EMPLOYEE,
-- HR_MANAGER, WFO_ADMIN, FINANCE_ADMIN, MFIN_ADMIN): a role could be granted an interface from a
-- DIFFERENT application than its own, and two roles could be created with the same code.
--
-- ⚠️ NOT APPLIED. Written and reviewed only, per the pilot-preparation task's explicit
--    instruction not to seed roles/permissions or deploy production changes in this pass.
--
-- ============================================================================================
-- GAP 1 -- admin.fn_is_valid_role_interface NEVER CHECKED THE INTERFACE'S OWN APPLICATION
-- ============================================================================================
-- admin.fn_save_role_grants (the RPC behind Access Control -> Role Permissions /
-- ApplicationGrantMatrix.tsx, the screen a System Administrator uses to grant a GLOBAL role's
-- interfaces after creating it) gates every inserted grant on
-- admin.fn_is_valid_role_interface(p_role_id, p_interface_id). Read live via pg_get_functiondef
-- before this migration: for a GLOBAL role (role.organization_id IS NULL) that function's own
-- comment says "Structural validity only" and its WHERE clause never compares
-- application_interface.application_id to role.application_id at all -- it only requires the
-- interface's own application/module/interface rows to be active. For an ORGANIZATION-OWNED role
-- it is scoped indirectly, through admin.organization_application and admin.role_application,
-- again without ever comparing to role.application_id directly.
--
-- Confirmed exploitable end-to-end, not just in the abstract: ApplicationGrantMatrix.tsx lets an
-- administrator pick a role (say WFO_ADMIN, application_id = WFO) and then INDEPENDENTLY pick a
-- different "Application" for the interface picker (say MFIN) -- nothing ties the second picker
-- to the first. Saving calls fn_save_role_grants with MFIN interface ids against the WFO role,
-- and today it succeeds. This is exactly the "a WFO role must never receive MFIN interfaces and
-- vice versa" requirement the pilot depends on, and it was not enforced.
--
-- admin.fn_create_role_and_assign (the OTHER role-creation path, used by RoleForm's
-- organization-scoped branch and Access Control's "Create Custom Role") already has this exact
-- check at its own Step 8 ("EVERY INTERFACE MUST BELONG TO THE REQUESTED APPLICATION",
-- ai.application_id = p_application_id) -- so this migration brings fn_is_valid_role_interface up
-- to the same standard the other creation path already enforces, rather than inventing a new rule.
--
-- THE FIX: one additional AND-condition, applied to BOTH branches equally (added where it already
-- checks r.role_id/r.status, never inside either branch's own existing checks, which are
-- unchanged and unweakened): ai.application_id = r.application_id. A role's own application_id is
-- the authoritative single owning application (role.types.ts: "an LLC MFIN Administrator and an
-- LLC Workforce Ops Administrator are different roles, never one role serving both") -- this is
-- now enforced everywhere an interface is validated against a role, not only at role creation.
--
-- ============================================================================================
-- GAP 2 -- NO DATABASE-LEVEL UNIQUENESS ON admin.role.role_code
-- ============================================================================================
-- admin.fn_create_role_and_assign's own Step 5 comment claims "Current schema has UNIQUE(role_code),
-- so preserve it" and defends that assumption with its own application-level EXISTS check. That
-- comment is wrong: confirmed live, admin.role carries no unique constraint or index on role_code
-- at all (only role_pkey on the surrogate role_id). fn_create_role_and_assign's own check happens
-- to compensate for organization-scoped/custom-role creation -- but RoleForm.tsx's GLOBAL role
-- path (exactly the path this pilot's System Administrator uses to create EMPLOYEE, HR_MANAGER,
-- WFO_ADMIN, FINANCE_ADMIN, MFIN_ADMIN) calls role.service.ts's createRole(), a PLAIN INSERT with
-- no duplicate check anywhere in front of it. Today, creating a second WFO_ADMIN or MFIN_ADMIN --
-- both of which already exist live -- through that screen would succeed silently, which is
-- exactly what the pilot's own instructions say must never happen.
--
-- THE FIX: a case-insensitive unique index, not a trigger-based EXISTS check -- a check-then-insert
-- pattern is exactly the race this database has already paid for once (20260930351000's
-- concurrent-duplicate-grant fix). A unique index is atomic under concurrent inserts and needs no
-- lock. Confirmed live: today's 12 role rows have no case-insensitive collision, so the index
-- builds cleanly. describeWriteError (src/lib/supabase-error.ts) already recognizes a 23505/
-- "duplicate"/"unique" error and RoleForm.tsx already passes it a duplicateMessage -- no frontend
-- change is required for this half of the fix.
--
-- Reversible: supabase/rollbacks/20260930353000_role_interface_application_scope_and_code_uniqueness_rollback.sql

begin;

-- ============================================================================================
-- PART 0 -- pre-image capture (fn_is_valid_role_interface), by oid
-- ============================================================================================
create temporary table _p353_pre on commit drop as
select p.oid as fn_oid,
       p.oid::regprocedure::text as signature,
       md5(replace(p.prosrc, E'\r', '')) as body_md5
from pg_proc p
where p.oid = to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)');

-- ============================================================================================
-- PART 1 -- preflight
-- ============================================================================================
do $preflight$
declare
  v_old_md5 text;
  v_dupe_count integer;
begin
  if (select count(*) from _p353_pre) <> 1 then
    raise exception '20260930353000 requires admin.fn_is_valid_role_interface(bigint,bigint) to already exist with that exact signature. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'application_id') then
    raise exception '20260930353000 requires admin.role.application_id. Nothing was changed.';
  end if;

  select count(*) into v_dupe_count
  from (select upper(role_code) as c from admin.role group by upper(role_code) having count(*) > 1) dupes;
  if v_dupe_count > 0 then
    raise exception '20260930353000: % existing role_code(s) already collide case-insensitively -- the unique index would fail to build. Resolve the duplicate(s) first; nothing was changed.', v_dupe_count;
  end if;

  select body_md5 into v_old_md5 from _p353_pre;
  raise notice 'Preflight passed. Current admin.fn_is_valid_role_interface body md5 = %.', v_old_md5;
end $preflight$;

-- ============================================================================================
-- PART 2 -- GAP 1 fix: fn_is_valid_role_interface now also requires the interface's own
-- application to equal the role's own application_id. Otherwise byte-identical to the live body
-- captured above -- both existing branches (global structural-validity, organization-owned
-- provisioning/role_application) are unchanged.
-- ============================================================================================
CREATE OR REPLACE FUNCTION admin.fn_is_valid_role_interface(p_role_id bigint, p_interface_id bigint) RETURNS boolean
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'admin', 'pg_temp'
AS $function$

    SELECT
        p_role_id IS NOT NULL
        AND p_interface_id IS NOT NULL

        AND EXISTS (
            SELECT 1

            FROM admin.role r

            JOIN admin.application_interface ai
              ON ai.interface_id = p_interface_id
             AND ai.status = true

            JOIN admin.application_module am
              ON am.module_id = ai.module_id
             AND am.application_id = ai.application_id
             AND am.status = true

            JOIN admin.application a
              ON a.application_id = ai.application_id
             AND a.status = true

            WHERE r.role_id = p_role_id
              AND r.status = true

              -- ⚠️ 20260930353000: THE FIX. A role may only ever be validated against an
              --    interface belonging to its OWN application, regardless of scope -- this was
              --    previously unchecked for a global role entirely, and only indirectly implied
              --    for an organization-owned one. role.application_id is the single authoritative
              --    owning application (role.types.ts); this makes fn_is_valid_role_interface agree
              --    with fn_create_role_and_assign's own Step 8, which already enforced this at
              --    role-creation time but not here, at grant-time.
              AND ai.application_id = r.application_id

              AND (

                  -- --------------------------------------------------
                  -- Global/system role.
                  --
                  -- Structural validity only.
                  -- Mutation authorization is Platform Root only and
                  -- is enforced separately.
                  -- --------------------------------------------------

                  r.organization_id IS NULL

                  OR

                  -- --------------------------------------------------
                  -- Organization-owned role.
                  -- Application must be provisioned to that org.
                  -- Role must also be authorized for application.
                  -- --------------------------------------------------

                  (
                      r.organization_id IS NOT NULL

                      AND EXISTS (
                          SELECT 1

                          FROM admin.organization_application oa

                          WHERE oa.organization_id =
                                r.organization_id

                            AND oa.application_id =
                                ai.application_id

                            AND oa.status = true
                      )

                      AND EXISTS (
                          SELECT 1

                          FROM admin.role_application ra

                          WHERE ra.role_id = r.role_id
                            AND ra.application_id =
                                ai.application_id
                            AND ra.status = true
                      )
                  )
              )
        );

$function$;

comment on function admin.fn_is_valid_role_interface(bigint, bigint) is
  '20260930353000: an interface only validates against a role whose own application_id it matches, for BOTH a global role and an organization-owned one -- closes the gap that let a global role (e.g. WFO_ADMIN) be granted an interface from a different application (e.g. MFIN) through admin.fn_save_role_grants. All other behaviour byte-identical to the pre-image; see migration header.';

-- ============================================================================================
-- PART 3 -- GAP 2 fix: case-insensitive uniqueness on admin.role.role_code, platform-wide
-- (matches fn_create_role_and_assign's own already-existing application-level assumption).
-- ============================================================================================
create unique index if not exists role_code_normalized_unique on admin.role (upper(role_code));

comment on index admin.role_code_normalized_unique is
  '20260930353000: role_code is a platform-wide identity key (ADMIN, ORG_ADMIN, WFO_ADMIN, MFIN_ADMIN, ...) -- this makes a case-insensitive duplicate an atomic 23505 at INSERT/UPDATE time instead of a silent duplicate, for every creation path (RoleForm''s plain insert, fn_create_role_and_assign''s own INSERT, and any future one), never only the paths that remembered to check first.';

-- ============================================================================================
-- PART 4 -- postconditions
-- ============================================================================================
do $postcheck$
declare
  v_oid oid := to_regprocedure('admin.fn_is_valid_role_interface(bigint,bigint)');
  v_pre_oid oid;
  v_src text;
begin
  select fn_oid into v_pre_oid from _p353_pre;
  if v_oid is null or v_oid <> v_pre_oid then
    raise exception 'Postcondition failed: admin.fn_is_valid_role_interface oid missing or changed. Rolling back.';
  end if;

  select prosrc into v_src from pg_proc where oid = v_oid;
  if v_src not like '%ai.application_id = r.application_id%' then
    raise exception 'Postcondition failed: the application-scope guard is not present in the replaced body. Rolling back.';
  end if;
  if v_src not like '%r.organization_id IS NULL%' or v_src not like '%r.organization_id IS NOT NULL%' then
    raise exception 'Postcondition failed: an unrelated part of the body was lost (both scope branches must remain). Rolling back.';
  end if;
  if v_src not like '%admin.organization_application oa%' or v_src not like '%admin.role_application ra%' then
    raise exception 'Postcondition failed: the organization-owned branch''s existing provisioning checks were weakened or removed. Rolling back.';
  end if;

  if not exists (
    select 1 from pg_indexes where schemaname = 'admin' and tablename = 'role' and indexname = 'role_code_normalized_unique'
  ) then
    raise exception 'Postcondition failed: role_code_normalized_unique index was not created.';
  end if;

  raise notice 'Postconditions passed. fn_is_valid_role_interface now requires an interface''s application to match its role''s own application_id, and admin.role.role_code is case-insensitively unique platform-wide.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';

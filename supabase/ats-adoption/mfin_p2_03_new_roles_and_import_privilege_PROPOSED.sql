-- Druthion One / MFin Build Playbook P2 — new roles and the IMPORT privilege.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p2_03_new_roles_and_import_privilege_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The playbook's five personas (Owner-operator, Accountant, Controller,
-- Auditor, Platform admin) need four role rows that do not exist today:
-- ACCOUNTANT, CONTROLLER, OWNER, AUDITOR. Confirmed read-only against
-- production on 2026-10-22: only HRMANAGER, EMPLOYEE, ORG_ADMIN, FINAD,
-- HRADMIN, WFOADMIN, AR_ADMIN, AP_ADMIN, READ01, ROLL001, ADMIN,
-- PLATFORM_ADMINISTRATOR, ADUSER, MFIN_ADMIN, WFO_ADMIN, DRUTHIAI_ADMIN,
-- DTS_CORE_ADMIN, QA_ROLE_20261012, CREATE001 exist; none of the four do.
--
-- The playbook also asks for export/import on every list screen, reusing
-- DOWNLOAD (already exists, privilege_id 12) for export and adding one new
-- privilege code, IMPORT, rather than inventing a second export code.
-- Confirmed read-only: no privilege_code = 'IMPORT' row exists today.
--
-- ⚠️ SCOPE OF THIS FILE — intentionally narrow. It creates:
--      the four role rows, and the IMPORT privilege row.
--    It does NOT populate admin.role_interface_privilege for these four
--    roles against the 45 existing MFin interfaces. That full grant matrix
--    (file 03_Role_Journeys_and_UAT.md, Section 2) needs to be re-verified
--    against live interface_id values one module at a time before being
--    written as INSERTs — doing it from memory in one pass risks silently
--    over- or under-granting a role, which CLAUDE.md rule 2 treats as a
--    security regression, not a cosmetic gap. That grant matrix is the next
--    proposed file (mfin_p2_04), not this one.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if MFIN application is missing/inactive, or
--           if any of the four role codes or the IMPORT privilege code
--           already exist (so this is never silently re-run over real rows).
--   PART 2  Insert IMPORT privilege.
--   PART 3  Insert ACCOUNTANT, CONTROLLER, OWNER, AUDITOR roles — MFIN
--           application_id, organization_id NULL, parent_role_id NULL,
--           org_assignable = true, is_platform_protected = false — matching
--           the existing FINAD / AR_ADMIN / AP_ADMIN / MFIN_ADMIN shape
--           exactly (confirmed read-only).
--   PART 4  Closing assertions.
--
-- Schema: admin. Idempotent on re-read (see preflight — a genuine second run
-- after a successful first run would fail the preflight on purpose, which is
-- correct: it means the rows already exist and nothing further is needed).
-- Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_application_id bigint; v_existing text;
begin
  select application_id into v_application_id
  from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then
    raise exception 'The MFIN application row is missing or inactive. Nothing was changed.';
  end if;
  if v_application_id <> 4 then
    raise exception 'Expected MFIN application_id = 4 (confirmed read-only on 2026-10-22), found %. Schema may have drifted — stop and re-check.', v_application_id;
  end if;

  select string_agg(role_code, ', ') into v_existing
  from admin.role where role_code in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR');
  if v_existing is not null then
    raise exception 'One or more of the four new role codes already exist (%). Nothing was changed.', v_existing;
  end if;

  if exists (select 1 from admin.privilege where privilege_code = 'IMPORT') then
    raise exception 'admin.privilege already has an IMPORT row. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — IMPORT privilege.
-- ============================================================================
insert into admin.privilege (privilege_code, privilege_name, privilege_description, status)
values ('IMPORT', 'Import', 'Bring records in from a file or another system (e.g. migration presets, bank statement import).', true);

-- ============================================================================
-- PART 3 — Four new roles.
-- ============================================================================
insert into admin.role (application_id, parent_role_id, role_code, role_name, role_description, status, organization_id, org_assignable, is_platform_protected)
values
  (4, null, 'ACCOUNTANT', 'Accountant',
   'Prepares transactions, journals and bank reconciliations. Cannot approve their own work (maker-checker).',
   true, null, true, false),
  (4, null, 'CONTROLLER', 'Controller',
   'Reviews and approves what accountants prepare, including reconciliation sign-off. Approval of a submission by its own preparer is blocked in the database, not just the UI.',
   true, null, true, false),
  (4, null, 'OWNER', 'Owner',
   'The business owner or founder. Full visibility into dashboards and reports; day-to-day entry and approval are normally delegated to Accountant/Controller roles.',
   true, null, true, false),
  (4, null, 'AUDITOR', 'Auditor',
   'Read-only visibility for an external auditor or investor: posted ledger, reconciliations and their certificates, reports. No create, update, delete or approve privilege on any interface.',
   true, null, true, false);

-- ============================================================================
-- PART 4 — Closing assertions.
-- ============================================================================
do $$
declare v_role_count int; v_priv_count int;
begin
  select count(*) into v_role_count from admin.role
  where role_code in ('ACCOUNTANT', 'CONTROLLER', 'OWNER', 'AUDITOR') and application_id = 4 and status = true;
  if v_role_count <> 4 then
    raise exception 'Expected exactly 4 new active roles, found %.', v_role_count;
  end if;

  select count(*) into v_priv_count from admin.privilege where privilege_code = 'IMPORT' and status = true;
  if v_priv_count <> 1 then
    raise exception 'Expected exactly 1 active IMPORT privilege row, found %.', v_priv_count;
  end if;

  raise notice 'Created roles ACCOUNTANT, CONTROLLER, OWNER, AUDITOR and privilege IMPORT. No interface grants were written — that is mfin_p2_04, a separate proposed file.';
end $$;

notify pgrst, 'reload schema';

commit;

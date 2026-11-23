-- Druthion One — register the MFIN Bank Accounts and Bank Statements pages as application_interface rows.
-- Forward-only. Rollback: supabase/rollbacks/20261019090000_register_mfin_bank_interfaces_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- CLAUDE.md rule 2: "A tab, menu entry or route appears ONLY because a database
-- row grants it... register the interface properly in a new migration." The
-- two interface rows this file documents (MFIN_ADM_BANK_ACCOUNT,
-- MFIN_ACC_BANK_STATEMENT) were confirmed live (read-only) BEFORE this file was
-- written -- they were not created by this migration, they already existed with
-- exactly the route, component_key, display_order and role grants captured
-- below. What was missing was the migration FILE: no file in this repo's
-- history registered them, so `mfin-navigation-registration.test.ts`'s own
-- cannot-drift guard (which reads migration SQL as the source of truth for
-- "which component keys are reachable") correctly flagged both keys as
-- orphaned the moment `mfin-component-registry.ts` was given their components.
--
-- This file closes that gap: it records the already-applied state so the
-- repo's migration history matches live, and the guard test passes. It is
-- IDEMPOTENT (INSERT ... WHERE NOT EXISTS, then UPDATE to the same confirmed
-- values) specifically so that running it against the live database it was
-- transcribed from changes nothing -- same discipline every other registration
-- migration here already follows.
--
-- ⚠️ NOT RE-APPLIED BY THIS SESSION WITHOUT THE OWNER'S GO -- confirm whether it
--    needs to run at all (the rows already exist) before pasting it anywhere.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight -- refuses if MFIN, its Administration/Accounting modules
--           or the Accounting Setup group are missing, naming which.
--   PART 2  MFIN_ADM_BANK_ACCOUNT -- a PAGE under MFIN_ADM_GRP_ACCOUNTING (the
--           same group Chart of Accounts and Fiscal & Periods sit in),
--           display_order 45 (between Chart of Accounts at 40 and Fiscal &
--           Periods at 50 -- confirmed live, already in that position).
--   PART 3  MFIN_ACC_BANK_STATEMENT -- a PAGE directly under the Accounting
--           module (no group -- same as Journal Entries, Posting Batches and
--           General Ledger, none of which sit under a group either),
--           display_order 40, after General Ledger (30).
--   PART 4  Grants, by role_code, matching exactly what is live today:
--           MFIN_ADMIN and FINAD hold FULL_ACCESS on both; AR_ADMIN and
--           AP_ADMIN hold READ on both. No role is created or newly assigned a
--           user here -- see the PR's own note that AR_ADMIN/AP_ADMIN have no
--           users yet.
--   PART 5  Closing assertions.
--
-- Schema: admin. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_admin_module_id bigint;
  v_accounting_module_id bigint;
  v_group_id bigint;
begin
  select application_id into v_application_id
  from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then
    raise exception 'The MFIN application row is missing or inactive. Nothing was changed.';
  end if;

  select module_id into v_admin_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;
  if v_admin_module_id is null then
    raise exception 'MFIN has no active MFIN_ADMIN module. Nothing was changed.';
  end if;

  select interface_id into v_group_id
  from admin.application_interface
  where application_id = v_application_id and module_id = v_admin_module_id
    and interface_code = 'MFIN_ADM_GRP_ACCOUNTING' and status = true;
  if v_group_id is null then
    raise exception 'The MFIN_ADM_GRP_ACCOUNTING group is missing. Nothing was changed.';
  end if;

  select module_id into v_accounting_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ACCOUNTING' and status = true;
  if v_accounting_module_id is null then
    raise exception 'MFIN has no active MFIN_ACCOUNTING module. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — Bank Accounts (Administration > Accounting Setup).
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_group_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;
  select interface_id into v_group_id from admin.application_interface
  where application_id = v_application_id and module_id = v_module_id
    and interface_code = 'MFIN_ADM_GRP_ACCOUNTING' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, v_group_id, 'MFIN_ADM_BANK_ACCOUNT', 'Bank Accounts',
         'Company, customer and vendor bank accounts used across MFin.',
         'PAGE', '/mfin/administration/bank-accounts', 'mfin.administration.bank_accounts', true, 45, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id
      and interface_code = 'MFIN_ADM_BANK_ACCOUNT');

  update admin.application_interface
  set parent_interface_id = v_group_id, interface_name = 'Bank Accounts',
      interface_description = 'Company, customer and vendor bank accounts used across MFin.',
      interface_type = 'PAGE', route = '/mfin/administration/bank-accounts',
      component_key = 'mfin.administration.bank_accounts', is_navigable = true,
      display_order = 45, status = true
  where application_id = v_application_id and module_id = v_module_id
    and interface_code = 'MFIN_ADM_BANK_ACCOUNT';
end $$;

-- ============================================================================
-- PART 3 — Bank Statements (Accounting).
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'MFIN' and status = true;
  select module_id into v_module_id from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ACCOUNTING' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, null, 'MFIN_ACC_BANK_STATEMENT', 'Bank Statements',
         'Imported statements for company bank accounts.',
         'PAGE', '/mfin/accounting/bank-statements', 'mfin.accounting.bank_statements', true, 40, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id
      and interface_code = 'MFIN_ACC_BANK_STATEMENT');

  update admin.application_interface
  set parent_interface_id = null, interface_name = 'Bank Statements',
      interface_description = 'Imported statements for company bank accounts.',
      interface_type = 'PAGE', route = '/mfin/accounting/bank-statements',
      component_key = 'mfin.accounting.bank_statements', is_navigable = true,
      display_order = 40, status = true
  where application_id = v_application_id and module_id = v_module_id
    and interface_code = 'MFIN_ACC_BANK_STATEMENT';
end $$;

-- ============================================================================
-- PART 4 — Grants, matching exactly what is live today (confirmed read-only
-- before this file was written): MFIN_ADMIN and FINAD hold FULL_ACCESS on
-- both interfaces; AR_ADMIN and AP_ADMIN hold READ on both. By role_code,
-- never role_name -- same pattern as 20260925100000.
-- ============================================================================
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code in ('MFIN_ADM_BANK_ACCOUNT', 'MFIN_ACC_BANK_STATEMENT')
join admin.privilege p on (
  (r.role_code in ('MFIN_ADMIN', 'FINAD') and p.privilege_code = 'FULL_ACCESS')
  or (r.role_code in ('AR_ADMIN', 'AP_ADMIN') and p.privilege_code = 'READ')
)
where r.role_code in ('MFIN_ADMIN', 'FINAD', 'AR_ADMIN', 'AP_ADMIN')
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id
      and rip.privilege_id = p.privilege_id);

-- ============================================================================
-- PART 5 — Closing assertions.
-- ============================================================================
do $$
declare v_bank_account_count int; v_bank_statement_count int;
begin
  select count(*) into v_bank_account_count
  from admin.application_interface
  where interface_code = 'MFIN_ADM_BANK_ACCOUNT' and status = true
    and component_key = 'mfin.administration.bank_accounts'
    and route = '/mfin/administration/bank-accounts';
  if v_bank_account_count <> 1 then
    raise exception 'Expected exactly one active MFIN_ADM_BANK_ACCOUNT interface, found %.', v_bank_account_count;
  end if;

  select count(*) into v_bank_statement_count
  from admin.application_interface
  where interface_code = 'MFIN_ACC_BANK_STATEMENT' and status = true
    and component_key = 'mfin.accounting.bank_statements'
    and route = '/mfin/accounting/bank-statements';
  if v_bank_statement_count <> 1 then
    raise exception 'Expected exactly one active MFIN_ACC_BANK_STATEMENT interface, found %.', v_bank_statement_count;
  end if;

  raise notice 'MFIN_ADM_BANK_ACCOUNT registered at /mfin/administration/bank-accounts; MFIN_ACC_BANK_STATEMENT at /mfin/accounting/bank-statements.';
end $$;

commit;

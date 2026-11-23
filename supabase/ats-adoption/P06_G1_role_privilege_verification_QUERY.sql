-- Druthion One — P06 G1 Bank Reconciliation Journal Linking
-- Read-only production verification query for role permissions
--
-- Purpose: Verify which roles can read journal entries (MFIN_ACC_JOURNAL READ)
--          and which can update bank reconciliations (MFIN_ACC_BANK_RECON UPDATE).
--
-- Production safety: READ-ONLY. No database changes. Results are data only.
-- Run this in the Supabase SQL Editor against the live production database.
--
-- Evidence labels:
--   VERIFIED — roles and privileges are confirmed from this query's results
--   NOT CONFIRMED — requires authorized environment testing (this query was run)

-- ============================================================================
-- Query: Role privilege matrix for bank reconciliation journal linking
-- ============================================================================

select
  r.role_id,
  r.role_code,
  r.role_name,
  r.status as role_status,
  a.application_code,

  -- MFIN_ACC_BANK_RECON UPDATE: necessary to modify exceptions
  coalesce(
    (select 'UPDATE' from admin.role_interface_privilege rip
     join admin.privilege p on p.privilege_id = rip.privilege_id
     join admin.application_interface ai on ai.interface_id = rip.interface_id
     where rip.role_id = r.role_id
       and ai.interface_code = 'MFIN_ACC_BANK_RECON'
       and p.privilege_code = 'UPDATE'
       and rip.status = true
       and rip.effect = 'ALLOW'
       and p.status = true
       and ai.status = true
     limit 1),
    'NOT GRANTED'
  ) as mfin_acc_bank_recon_update,

  -- MFIN_ACC_JOURNAL READ: necessary for journal picker in exception workflow
  coalesce(
    (select 'READ' from admin.role_interface_privilege rip
     join admin.privilege p on p.privilege_id = rip.privilege_id
     join admin.application_interface ai on ai.interface_id = rip.interface_id
     where rip.role_id = r.role_id
       and ai.interface_code = 'MFIN_ACC_JOURNAL'
       and p.privilege_code = 'READ'
       and rip.status = true
       and rip.effect = 'ALLOW'
       and p.status = true
       and ai.status = true
     limit 1),
    'NOT GRANTED'
  ) as mfin_acc_journal_read,

  -- Can link journals? True if has BOTH UPDATE on BANK_RECON AND READ on JOURNAL
  (
    select count(*) = 2
    from (
      -- Check UPDATE on MFIN_ACC_BANK_RECON
      select 1 from admin.role_interface_privilege rip
      join admin.privilege p on p.privilege_id = rip.privilege_id
      join admin.application_interface ai on ai.interface_id = rip.interface_id
      where rip.role_id = r.role_id
        and ai.interface_code = 'MFIN_ACC_BANK_RECON'
        and p.privilege_code = 'UPDATE'
        and rip.status = true and rip.effect = 'ALLOW'
        and p.status = true and ai.status = true
      union all
      -- Check READ on MFIN_ACC_JOURNAL
      select 1 from admin.role_interface_privilege rip
      join admin.privilege p on p.privilege_id = rip.privilege_id
      join admin.application_interface ai on ai.interface_id = rip.interface_id
      where rip.role_id = r.role_id
        and ai.interface_code = 'MFIN_ACC_JOURNAL'
        and p.privilege_code = 'READ'
        and rip.status = true and rip.effect = 'ALLOW'
        and p.status = true and ai.status = true
    ) as checks
  ) as can_link_adjusting_journals

from admin.role r
join admin.application a on a.application_id = r.application_id
where a.application_code = 'MFIN'
  and r.status = true
order by r.role_code asc;

-- ============================================================================
-- Interpretation guide
-- ============================================================================
--
-- can_link_adjusting_journals = true
--   This role can successfully use the journal picker in the bank reconciliation
--   exception workflow (has both prerequisites: UPDATE on BANK_RECON, READ on JOURNAL).
--
-- can_link_adjusting_journals = false
--   This role lacks at least one required privilege.
--   Check the individual columns to see which is missing.
--
-- mfin_acc_bank_recon_update / mfin_acc_journal_read
--   'UPDATE' / 'READ' — privilege is granted (active, effect=ALLOW)
--   'NOT GRANTED' — privilege is not found or is denied/inactive
--
-- role_status = false
--   Role is disabled in the database and cannot be assigned to users,
--   even if its privilege rows are active. This is uncommon; verify
--   that the role should be active.
--
-- ============================================================================
-- Verification instructions for the repository record
-- ============================================================================
--
-- 1. Save this query's results.
-- 2. Cross-reference against `docs/mfin-playbook/reports/MFIN_P06_recon_2026-10-27.md`
--    and the role assignments for any pilot test.
-- 3. Confirm that roles intended to use bank reconciliation (e.g., MFIN_ADMIN,
--    FINANCE_ADMIN, or organization-level bank recon approvers) show
--    can_link_adjusting_journals = true.
-- 4. If any role that SHOULD have access shows false, or if access is
--    granted to a role that SHOULD NOT have it, record the variance
--    and the reason for the variance as a comment in this file.
-- 5. Run this query again after any role or privilege changes affecting
--    MFIN_ACC_BANK_RECON or MFIN_ACC_JOURNAL to re-verify the matrix.

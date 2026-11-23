-- ============================================================================
-- COMBINED ROLLBACK BUNDLE for mfin_c5_to_c8_combined_RUNALL_PROPOSED.sql
-- ============================================================================
-- Reverse order: C8 first, then C7, then C6, then C5. Byte-for-byte
-- concatenation of the four individual rollback files (C7's rollback
-- regenerated 2026-10-22 along with the forward file's RLS fix). Reminder
-- (from C8's own rollback): it removes the bank_account/bank_statement/
-- bank_statement_line fixture rows but CANNOT delete the two posted
-- TEST_FIXTURE journal entries — mfin_p2_04's immutability trigger blocks
-- that by design. A NOTICE in that section will say so again.
-- ============================================================================


-- ############################################################################
-- SECTION C8 rollback — mfin_p7a_02_test_fixture_amazon001_PROPOSED_rollback.sql
-- ############################################################################

-- Rollback for mfin_p7a_02_test_fixture_amazon001_PROPOSED.sql
--
-- ⚠️ THIS ROLLBACK IS PARTIAL BY DESIGN. It removes the bank_account,
-- bank_statement, and bank_statement_line rows the forward file added —
-- none of those are immutable yet (no APPROVED reconciliation can exist to
-- lock them). It does NOT and CANNOT delete the two TEST_FIXTURE journal
-- entries: mfin_p2_04's posted-journal immutability trigger (already live,
-- protecting every real journal in production) blocks it, with no fixture
-- exception. If those two journals ever need to come out of org 180's
-- books, the correction is a reversal journal via
-- mfin.fn_mfin_reverse_journal — the same path every real correction uses
-- — run separately, deliberately, by the owner. This file will say so in a
-- NOTICE rather than silently leaving the impression everything was undone.

begin;

delete from mfin.bank_statement_line where statement_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid;
delete from mfin.bank_statement where id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid;
delete from mfin.bank_account where id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid;

do $$
declare v_count int;
begin
  select count(*) into v_count from mfin.journal_entry where organization_id = 180 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED';
  if v_count > 0 then
    raise notice '% TEST_FIXTURE journal(s) remain POSTED on org 180 and were NOT removed — posted journals are immutable by design (mfin_p2_04). Reverse them with mfin.fn_mfin_reverse_journal if they need to leave the books.', v_count;
  end if;
end $$;

commit;


-- ############################################################################
-- SECTION C7 rollback — mfin_p7a_01_bank_reconciliation_PROPOSED_rollback.sql (FIXED)
-- ############################################################################

-- Rollback for mfin_p7a_01_bank_reconciliation_PROPOSED.sql
begin;

-- PART 0 — restore fn_mfin_assert_tenant_fk to its pre-P7A body (drops the
-- 'bank statement line' / 'journal entry line' branches added by the
-- forward file; every other branch, comment and the fail-closed else are
-- carried forward unchanged, matching the live function as read before
-- this file was written).
create or replace function mfin.fn_mfin_assert_tenant_fk(p_organization_id bigint, p_entity text, p_id uuid)
returns void
language plpgsql
stable
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_owner bigint;
begin
  if p_id is null then
    raise exception '% is required.', p_entity using errcode = 'null_value_not_allowed';
  end if;

  case p_entity
    when 'legal entity'     then select organization_id into v_owner from mfin.legal_entity      where id = p_id;
    when 'customer'         then select organization_id into v_owner from mfin.customer          where id = p_id;
    when 'vendor'           then select organization_id into v_owner from mfin.vendor            where id = p_id;
    when 'accounting book'  then select organization_id into v_owner from mfin.accounting_book   where id = p_id;
    when 'payment term'     then select organization_id into v_owner from mfin.payment_term      where id = p_id;
    when 'project'          then select organization_id into v_owner from mfin.project           where id = p_id;
    when 'accounting period' then
      select mfin.fn_mfin_org_of_fiscal_year(ap.fiscal_year_id) into v_owner
      from mfin.accounting_period ap where ap.id = p_id;
    when 'account' then
      select mfin.fn_mfin_org_of_chart_of_accounts(a.chart_of_accounts_id) into v_owner
      from mfin.account a where a.id = p_id;
    else raise exception 'Internal: no tenant rule defined for entity kind %.', p_entity;
  end case;

  if v_owner is null then
    raise exception 'The selected % does not exist.', p_entity using errcode = 'foreign_key_violation';
  end if;
  if v_owner <> p_organization_id then
    raise exception 'The selected % belongs to a different organization.', p_entity
      using errcode = 'insufficient_privilege';
  end if;
end $function$;

-- PART 12 — unregister the interface.
delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ACC_BANK_RECON';
delete from admin.application_interface where interface_code = 'MFIN_ACC_BANK_RECON';

-- PART 11 — restore bank_statement/bank_statement_line policies to {public} (G4 undo),
-- using each policy's exact live USING expression (read from pg_get_expr(polqual,
-- polrelid) before the forward file ran), not a guessed simplification.
drop policy if exists mfin_active_organization_only on mfin.bank_statement;
create policy mfin_active_organization_only on mfin.bank_statement
  as restrictive for all to public using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement;
create policy must_change_password_guard on mfin.bank_statement
  as restrictive for all to public using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_select on mfin.bank_statement;
create policy mfin_bank_statement_select on mfin.bank_statement
  as permissive for select to public using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

drop policy if exists mfin_active_organization_only on mfin.bank_statement_line;
create policy mfin_active_organization_only on mfin.bank_statement_line
  as restrictive for all to public using (organization_id is null or organization_id = admin.fn_caller_organization_id());
drop policy if exists must_change_password_guard on mfin.bank_statement_line;
create policy must_change_password_guard on mfin.bank_statement_line
  as restrictive for all to public using (admin.fn_session_must_change_password() is not true);
drop policy if exists mfin_bank_statement_line_select on mfin.bank_statement_line;
create policy mfin_bank_statement_line_select on mfin.bank_statement_line
  as permissive for select to public using (organization_id = any (mfin.fn_mfin_privileged_orgs(array['MFIN_ACC_BANK_STATEMENT'], 'READ')));

-- PART 8 — bank_statement/bank_statement_line lock triggers.
drop trigger if exists trg_mfin_guard_bank_statement_line_locked on mfin.bank_statement_line;
drop trigger if exists trg_mfin_guard_bank_statement_locked on mfin.bank_statement;
drop function if exists mfin.fn_mfin_guard_bank_statement_locked();

-- PART 10/9 — balance function and view.
drop function if exists mfin.fn_mfin_bank_gl_balance(uuid, uuid, date);
drop view if exists mfin.v_bank_gl_line;

-- PART 8/7/6/5/4/3 — new tables, their triggers and functions (CASCADE via explicit drops).
drop trigger if exists trg_mfin_guard_recon_event_immutable on mfin.bank_reconciliation_event;
drop function if exists mfin.fn_mfin_guard_recon_event_immutable();
drop trigger if exists trg_mfin_guard_recon_event_org on mfin.bank_reconciliation_event;
drop function if exists mfin.fn_mfin_guard_recon_event_org();
drop table if exists mfin.bank_reconciliation_event;

drop trigger if exists trg_mfin_guard_recon_adjustment_immutable on mfin.bank_reconciliation_adjustment;
drop function if exists mfin.fn_mfin_guard_recon_adjustment_immutable();
drop trigger if exists trg_mfin_guard_recon_adjustment_alignment on mfin.bank_reconciliation_adjustment;
drop function if exists mfin.fn_mfin_guard_recon_adjustment_alignment();
drop table if exists mfin.bank_reconciliation_adjustment;

drop trigger if exists trg_mfin_guard_recon_match_immutable on mfin.bank_reconciliation_match;
drop function if exists mfin.fn_mfin_guard_recon_match_immutable();
drop trigger if exists trg_mfin_guard_recon_match_alignment on mfin.bank_reconciliation_match;
drop function if exists mfin.fn_mfin_guard_recon_match_alignment();
drop table if exists mfin.bank_reconciliation_match;

drop trigger if exists trg_mfin_guard_bank_reconciliation_immutable on mfin.bank_reconciliation;
drop function if exists mfin.fn_mfin_guard_bank_reconciliation_immutable();
drop table if exists mfin.bank_reconciliation;

-- PART 2 — bank_statement new columns.
drop index if exists mfin.uq_mfin_bank_statement_account_file_hash;
alter table mfin.bank_statement
  drop column if exists source_file_sha256,
  drop column if exists import_job_id;

notify pgrst, 'reload schema';

commit;


-- ############################################################################
-- SECTION C6 rollback — mfin_p6_01_posting_batch_review_PROPOSED_rollback.sql
-- ############################################################################

-- Rollback for mfin_p6_01_posting_batch_review_PROPOSED.sql
begin;

drop view if exists mfin.v_posting_batch_totals;
drop function if exists mfin.fn_mfin_review_posting_batch(uuid, text, text);
drop trigger if exists trg_mfin_guard_posting_batch_review_immutable on mfin.posting_batch_review;
drop function if exists mfin.fn_mfin_guard_posting_batch_review_immutable();
drop table if exists mfin.posting_batch_review;

notify pgrst, 'reload schema';

commit;


-- ############################################################################
-- SECTION C5 rollback — mfin_p5_01_bank_transfer_PROPOSED_rollback.sql
-- ############################################################################

-- Rollback for mfin_p5_01_bank_transfer_PROPOSED.sql
begin;

delete from admin.role_interface_privilege rip
using admin.application_interface ai
where ai.interface_id = rip.interface_id and ai.interface_code = 'MFIN_ACC_TRANSFER';

delete from admin.application_interface where interface_code = 'MFIN_ACC_TRANSFER';

drop function if exists mfin.fn_mfin_create_bank_transfer(jsonb);

notify pgrst, 'reload schema';

commit;

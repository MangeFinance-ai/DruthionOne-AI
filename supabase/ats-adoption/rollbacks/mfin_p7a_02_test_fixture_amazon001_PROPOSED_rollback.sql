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

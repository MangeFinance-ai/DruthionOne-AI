-- Rollback for mfin_c8z_02_opening_balance_zappos221_PROPOSED.sql
--
-- ⚠️ THERE IS NOTHING THIS FILE CAN DELETE. The opening-balance journal is POSTED and
-- posted journals are immutable (mfin_p2_04), with no fixture exception. Account 3900,
-- if C8z-OB created it, is referenced by that journal's line and stays too.
-- To take the opening out of org 221's books, reverse the journal with
-- mfin.fn_mfin_reverse_journal (deliberately, as the owner). This file only reports it.
begin;

do $$
declare r record;
begin
  for r in select je.id, je.journal_number, je.journal_date from mfin.journal_entry je
           where je.organization_id = 221 and je.source_document_type = 'TEST_FIXTURE_OPENING' and je.status_code = 'POSTED' loop
    raise notice 'Posted TEST_FIXTURE_OPENING journal % (%, id %) remains; reverse it with mfin.fn_mfin_reverse_journal to remove its effect.', r.journal_number, r.journal_date, r.id;
  end loop;
end $$;

commit;

select (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE_OPENING' and status_code = 'POSTED') as opening_journals_remaining,
       'nothing deleted: posted journals are reversed, not removed' as outcome;

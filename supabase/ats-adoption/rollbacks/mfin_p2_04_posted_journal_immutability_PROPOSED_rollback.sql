-- Rollback for mfin_p2_04_posted_journal_immutability_PROPOSED.sql
begin;

drop trigger if exists trg_mfin_guard_journal_entry_immutable on mfin.journal_entry;
drop trigger if exists trg_mfin_guard_journal_entry_line_immutable on mfin.journal_entry_line;
drop function if exists mfin.fn_mfin_guard_journal_entry_immutable();
drop function if exists mfin.fn_mfin_guard_journal_entry_line_immutable();

notify pgrst, 'reload schema';

commit;

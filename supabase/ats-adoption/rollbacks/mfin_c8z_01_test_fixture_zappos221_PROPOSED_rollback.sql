-- Rollback for mfin_c8z_01_test_fixture_zappos221_PROPOSED.sql
--
-- ⚠️ PARTIAL BY DESIGN. Removes the bank_account, bank_statement and the four
-- bank_statement_line rows C8z added. It does NOT and CANNOT delete the two
-- TEST_FIXTURE journals: posted journals are immutable (mfin_p2_04), with no fixture
-- exception. If they must leave org 221's books, reverse them with
-- mfin.fn_mfin_reverse_journal, deliberately and separately. A NOTICE says so.
--
-- ⚠️ REFUSES if any reconciliation, match or adjustment references the fixture: those are
-- business records (C7 makes events immutable), and their foreign keys would block the
-- delete anyway. Rolled-back C11 TEST runs leave none.
--
-- ⚠️ NEEDS C11b. C7's statement-lock trigger function failed on every DELETE of
-- mfin.bank_statement; C11b (mfin_c11b_01_baseline_and_fixes) fixes it. This file refuses
-- unless the live trigger function has C11b's body (md5 612331b240469f17289c12444ae5e3ba).
-- An earlier revision disabled the trigger around its one delete instead; that workaround
-- is gone. The trigger stays on throughout and still guards approved reconciliations.
begin;

do $$
begin
  if exists (select 1 from mfin.bank_reconciliation where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002'
                                                       or bank_account_id = '22100000-c8c8-4c8c-8c8c-000000000001')
     or exists (select 1 from mfin.bank_reconciliation_match m
                join mfin.bank_statement_line l on l.id = m.statement_line_id
                where l.statement_id = '22100000-c8c8-4c8c-8c8c-000000000002')
     or exists (select 1 from mfin.bank_reconciliation_adjustment a
                join mfin.bank_statement_line l on l.id = a.statement_line_id
                where l.statement_id = '22100000-c8c8-4c8c-8c8c-000000000002') then
    raise exception 'C8z rollback refused: a reconciliation, match or adjustment references the fixture. Nothing was changed.';
  end if;
  if (select md5(p.prosrc) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
      where n.nspname = 'mfin' and p.proname = 'fn_mfin_guard_bank_statement_locked') is distinct from '612331b240469f17289c12444ae5e3ba' then
    raise exception 'C8z rollback refused: the statement-lock trigger function is not C11b''s fixed body, so the statement delete would fail. Apply C11b first. Nothing was changed.';
  end if;
end $$;

delete from mfin.bank_statement_line where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002';

delete from mfin.bank_statement where id = '22100000-c8c8-4c8c-8c8c-000000000002';

delete from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001';

do $$
declare v_count int;
begin
  if exists (select 1 from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001')
     or exists (select 1 from mfin.bank_statement where id = '22100000-c8c8-4c8c-8c8c-000000000002')
     or exists (select 1 from mfin.bank_statement_line where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002') then
    raise exception 'C8z rollback incomplete: fixture bank-side rows remain.';
  end if;
  select count(*) into v_count from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED';
  if v_count > 0 then
    raise notice '% TEST_FIXTURE journal(s) remain POSTED on org 221 and were NOT removed: posted journals are immutable (mfin_p2_04). Reverse them with mfin.fn_mfin_reverse_journal if they need to leave the books.', v_count;
  end if;
end $$;

commit;

select (select count(*) from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001') as bank_accounts,
       (select count(*) from mfin.bank_statement_line where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002') as lines,
       (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED') as fixture_journals_remaining,
       'C8z bank-side rows removed' as outcome;

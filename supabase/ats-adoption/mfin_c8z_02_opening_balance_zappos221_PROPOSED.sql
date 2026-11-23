-- Druthion One / MFin — C8z-OB: opening-balance journal for the C8z test bank account (Zappos (Test), org 221).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c8z_02_opening_balance_zappos221_PROPOSED_rollback.sql
--
-- WHAT IT ADDS: one POSTED journal through fn_mfin_write_journal, source type
-- TEST_FIXTURE_OPENING, dated 2026-01-31:
--   Dr 1010 Operating Bank Account     50,000.00
--   Cr 3900 Opening Balance Equity     50,000.00
-- so GL 1010 holds the test statement's 50,000.00 opening on the day before its period.
-- Under C11b's first-reconciliation baseline rule (baseline date = period_start - 1 =
-- 2026-01-31) this line is cleared by the opening balance, the baseline check holds, and
-- the C11 TEST's difference becomes 0.00.
-- 3900 is created, if missing, by mfin.fn_mfin_ensure_opening_equity_account: the app's
-- own path (the one fn_mfin_post_opening_balances uses), which inserts the account into
-- the legal entity's chart. That is the only non-journal write.
-- Its own source type keeps it apart from the fixture's two TEST_FIXTURE journals, whose
-- count (exactly 2) C8/C8z assert.
--
-- REFUSES, writing nothing, unless: the fixture is live; January 2026 (2026-01-31) is in
-- an OPEN period of the legal entity; GL 1010 has NO posted activity on or before
-- 2026-01-31 (otherwise 50,000.00 would not make the baseline hold, and the owner should
-- decide); C11b is applied; no opening journal exists yet.
-- No auth.uid(), no admin.app_user. Actor: riley.testadmin@amazon.com (7529aa5b-51d7-46d1-9c82-f226f33fd72a), the C8z actor.
--
-- ⚠️ WRITES DATA to the real org 221. A posted journal is immutable (mfin_p2_04): the
--    rollback can only report it; it leaves the books by reversal.
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- Ends with a SELECT after COMMIT: opening_journals | gl_1010_at_2026_01_31 | outcome.

begin;

do $$
declare
  v_org bigint := 221;
  v_entity uuid := 'd08c721c-7eb2-4965-b9fd-a98f20d15bbf';
  v_book uuid := 'fadd25f8-05f4-4574-b5bf-42ee95c8410d';
  v_1010 uuid := 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c';
  v_actor uuid;
begin
  if not exists (select 1 from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001' and organization_id = v_org and gl_account_id = v_1010) then
    raise exception 'C8z-OB preflight: the C8z test bank account 22100000-c8c8-4c8c-8c8c-000000000001 on GL 1010 is not live in org 221. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.accounting_book where id = v_book and organization_id = v_org and legal_entity_id = v_entity
                 and book_type = 'PRIMARY' and status = 'ACTIVE') then
    raise exception 'C8z-OB preflight: the PRIMARY book fadd25f8-05f4-4574-b5bf-42ee95c8410d was not found. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
                 where a.id = v_1010 and a.account_code = '1010' and c.legal_entity_id = v_entity) then
    raise exception 'C8z-OB preflight: account 1010 b9614e46-9ea5-498e-a5d4-955bf1d6a98c is not in the legal entity''s chart. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.accounting_period ap join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
                 join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
                 where fc.legal_entity_id = v_entity and ap.status_code = 'OPEN' and date '2026-01-31' between ap.start_date and ap.end_date) then
    raise exception 'C8z-OB preflight: JANUARY 2026 IS NOT OPEN for org 221 (no OPEN period covers 2026-01-31). Nothing was changed. Tell Claude: the opening journal needs another date, and the baseline then needs to match it.';
  end if;
  if exists (select 1 from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
             where l.account_id = v_1010 and je.organization_id = v_org and je.status_code = 'POSTED' and je.journal_date <= date '2026-01-31') then
    raise exception 'C8z-OB preflight: GL 1010 already has posted activity on or before 2026-01-31 in org 221 (balance %). A 50,000.00 opening would not make the baseline hold. Nothing was changed.',
      (select sum(l.debit_amount - l.credit_amount) from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
       where l.account_id = v_1010 and je.organization_id = v_org and je.status_code = 'POSTED' and je.journal_date <= date '2026-01-31');
  end if;
  if exists (select 1 from mfin.journal_entry where organization_id = v_org and source_document_type = 'TEST_FIXTURE_OPENING') then
    raise exception 'C8z-OB preflight: org 221 already has a TEST_FIXTURE_OPENING journal. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.business_error where error_code = 'RCN-010') then
    raise exception 'C8z-OB preflight: C11b (the baseline rule) is not applied; apply it first. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_ensure_opening_equity_account') then
    raise exception 'C8z-OB preflight: mfin.fn_mfin_ensure_opening_equity_account not found. Nothing was changed.';
  end if;
  select u.id into v_actor from auth.users u where u.id = '7529aa5b-51d7-46d1-9c82-f226f33fd72a';
  if v_actor is null then raise exception 'C8z-OB preflight: the actor could not be resolved. Nothing was changed.'; end if;
  perform set_config('opening.actor', v_actor::text, true);
end $$;

do $$
declare
  v_org bigint := 221;
  v_entity uuid := 'd08c721c-7eb2-4965-b9fd-a98f20d15bbf';
  v_book uuid := 'fadd25f8-05f4-4574-b5bf-42ee95c8410d';
  v_1010 uuid := 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c';
  v_actor uuid := current_setting('opening.actor')::uuid;
  v_3900 uuid;
  v_number text;
  v_je uuid;
begin
  v_3900 := mfin.fn_mfin_ensure_opening_equity_account(v_entity, v_actor);
  if not exists (select 1 from mfin.account a3 join mfin.account a1 on a1.chart_of_accounts_id = a3.chart_of_accounts_id
                 where a3.id = v_3900 and a3.account_code = '3900' and a1.id = v_1010) then
    raise exception 'C8z-OB: account 3900 did not land in 1010''s chart.';
  end if;
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', date '2026-01-31');
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, date '2026-01-31', v_number, 'GL', 'TEST_FIXTURE_OPENING',
    'TEST FIXTURE — opening balance of test bank account BANK-1010-TEST (50,000.00), so a first reconciliation''s baseline holds',
    jsonb_build_array(
      jsonb_build_object('a', v_1010, 'd', 'TEST FIXTURE opening balance', 'dr', 50000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', v_3900, 'd', 'TEST FIXTURE opening balance', 'dr', 0, 'cr', 50000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );
end $$;

do $$
declare v_bal numeric;
begin
  if (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE_OPENING' and status_code = 'POSTED') <> 1 then
    raise exception 'Expected exactly one posted TEST_FIXTURE_OPENING journal in org 221.';
  end if;
  select coalesce(sum(l.debit_amount - l.credit_amount), 0) into v_bal
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where l.account_id = 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c' and je.organization_id = 221 and je.status_code = 'POSTED' and je.journal_date <= date '2026-01-31';
  if v_bal <> 50000.00 then raise exception 'GL 1010 at 2026-01-31 is %, expected 50,000.00.', v_bal; end if;
  if (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE') <> 2 then
    raise exception 'The fixture''s two TEST_FIXTURE journals are no longer exactly two.';
  end if;
end $$;

commit;

select (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE_OPENING' and status_code = 'POSTED') as opening_journals,
       (select coalesce(sum(l.debit_amount - l.credit_amount), 0) from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
        where l.account_id = 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c' and je.organization_id = 221 and je.status_code = 'POSTED' and je.journal_date <= date '2026-01-31') as gl_1010_at_2026_01_31,
       case when (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE_OPENING' and status_code = 'POSTED') = 1
            then 'C8z-OB LIVE' else 'C8z-OB NOT LIVE' end as outcome;

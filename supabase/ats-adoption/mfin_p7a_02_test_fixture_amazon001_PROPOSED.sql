-- Druthion One / MFin Build Playbook P7A — test fixture data for AMAZON 001 (org 180).
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p7a_02_test_fixture_amazon001_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- P7A's own test list ("apply/rollback/reapply; each unique index rejects a
-- duplicate; ...; view totals agree with the old balance function; existing
-- bank import tests pass") cannot be run against production with zero bank
-- data anywhere. Confirmed read-only, at the owner's direction (use an
-- existing organization rather than inventing a synthetic one):
--   - ZOHO-T01 (org 223): has user roles, but NO MFin setup at all — no
--     accounting book, no legal entity, no chart of accounts.
--   - AMAZON 001 (org 180): has one book (PRIMARY), one legal entity, one
--     active chart of accounts, and account 1010 "Operating Bank Account"
--     with reconciliation_required=true / control_account=false — but zero
--     bank_account, bank_statement, bank_statement_line, or posted journal
--     rows. Every one of the 5 organizations with any MFin book at all is
--     in the same state — none has bank-side data to reconcile against.
-- AMAZON 001 is the one the owner pointed at that already has a usable
-- book/entity/chart, so this file adds the missing bank-side layer to it —
-- nothing else about org 180 is touched.
--
-- This is clearly-labeled TEST FIXTURE data, not a real bank account: no
-- real institution, no real account number (account_number_enc below is a
-- placeholder byte string, not run through the app's real encryption
-- pipeline — it will not decrypt to anything meaningful, which is correct
-- for fixture data and is flagged so nobody mistakes it for a usable
-- encrypted value), no real money movement. Journal dates are in Feb 2026
-- (an already-open period), not today, so this reads unambiguously as
-- historical test data rather than something that just happened.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ⚠️ UNLIKE EVERY OTHER FILE IN THIS PROGRAM SO FAR, THIS ONE WRITES DATA,
--    not just schema. It adds one bank_account, one bank_statement, four
--    bank_statement_line rows, and two POSTED journal entries to the real
--    AMAZON 001 (org 180) organization. Read it in full before applying.
--
-- ============================================================================
-- A CONSEQUENCE OF P2's OWN WORK, FLAGGED SO THE ROLLBACK ISN'T A SURPRISE
-- ============================================================================
-- mfin_p2_04 (already live) made posted journal_entry/journal_entry_line
-- rows immutable — UPDATE/DELETE raise, with one narrow exception for
-- fn_mfin_reverse_journal's reversal-linking. That protection does not
-- get a fixture-data exception: the two journals this file posts are
-- posted the same way any real journal is, through fn_mfin_write_journal,
-- and are just as immutable afterward. The rollback file removes the
-- bank_account/bank_statement/bank_statement_line rows (none of those are
-- immutable yet — no APPROVED reconciliation can exist to lock them) but
-- CANNOT delete the two journal entries. If they ever need to come out of
-- org 180's books, that is a reversal (fn_mfin_reverse_journal), the same
-- correction path every real journal uses — never a delete.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — re-confirms org 180's shape and that none of this
--           fixture already exists.
--   PART 2  mfin.bank_account — one ORGANIZATION-owned account on GL 1010.
--   PART 3  mfin.bank_statement — Feb 2026, opening 50,000.00 / closing
--           65,500.00 (consistent with the four lines below).
--   PART 4  mfin.bank_statement_line — four lines: two with an obvious GL
--           counterpart (posted in Part 5), two deliberately left
--           unmatched (a bank charge and an unidentified deposit) so
--           P7B's exception path has something real to find.
--   PART 5  Two posted journal entries via fn_mfin_write_journal (module
--           GL, source type TEST_FIXTURE, prefix TST) — the GL side of
--           lines 1 and 2.
--   PART 6  Closing assertions.
--
-- ============================================================================
-- REVISION 2026-10-23 — C8 first attempt failed, nothing was written
-- ============================================================================
-- The first run in the SQL Editor failed at PART 4 with
--   ERROR 23502: null value in column "duplicate_hash" of relation
--   "bank_statement_line" violates not-null constraint
-- and the whole transaction rolled back (re-checked live afterward: org 180
-- has 0 bank accounts and 0 statement lines). C5, C6 and C7 are live and are
-- not part of this file. Changes:
--   - PART 4 now supplies duplicate_hash, built the same way
--     mfin.fn_mfin_import_bank_statement builds it:
--       md5(bank_account_id::text || '|' || posting_date::text || '|' ||
--           round(amount,2)::text || '|' || lower(coalesce(reference,'')) || '|' ||
--           lower(coalesce(description,'')) || '|' || <occurrence>)
--     where <occurrence> is 1 for the first line with that exact tuple, 2 for
--     the next, and so on. The fixture's four tuples are all distinct, so every
--     occurrence is 1, but it is computed with row_number(), not hardcoded, so
--     a copied line can't silently get the same hash.
--     ⚠️ The formula here comes from the owner's description of the live function.
--     This file's author could not read the live function body. PART 1b checks
--     that the function exists and mentions duplicate_hash and md5. It cannot
--     prove the expressions match character for character, so compare them
--     with pg_get_functiondef before applying.
--   - PART 1b (new) is a schema drift guard. It reads information_schema.columns
--     and stops, with nothing written, if mfin.bank_statement or
--     mfin.bank_statement_line has a NOT NULL column with no default that this
--     file does not supply. The next missing column fails the preflight by
--     name, not halfway through the inserts.
--   - Amount sign: unchanged and already correct. Amounts are signed (money in
--     positive, money out negative), direction = 'IN' when amount > 0 and
--     'OUT' when amount < 0. PART 6 now asserts this on every line.
--   - PART 6 also asserts that no fixture line has a null duplicate_hash,
--     that each stored hash equals the recomputed formula, and that
--     opening_balance + sum(amount) = closing_balance.
--   - Nothing in this file calls a function that reads auth.uid().
--     fn_mfin_write_journal, fn_mfin_next_journal_number, fn_mfin_batch_for
--     and fn_mfin_period_for_date take the actor as a parameter or don't need
--     one.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_org bigint := 180;
  v_book uuid := '6cc7b510-bfda-4f98-a08b-7ad9a7ed4683';
  v_entity uuid := '2a73015d-b293-4962-abba-4204b67b9cb8';
  v_acct_1010 uuid := 'e7879073-9e10-49a5-8978-2ba64d94f89c';
  v_acct_1100 uuid := '5f225aca-7e04-4309-9bcc-0a176885ecdb';
  v_acct_2000 uuid := '5b765939-4da6-4e56-a967-ad139b1b95d9';
begin
  if not exists (select 1 from admin.organization where organization_id = v_org and organization_code = 'AMAZON 001' and status = true) then
    raise exception 'Organization 180 is not AMAZON 001 / is not active. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.accounting_book where id = v_book and organization_id = v_org and book_type = 'PRIMARY') then
    raise exception 'The expected PRIMARY book for org 180 was not found at the expected id. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.legal_entity where id = v_entity and organization_id = v_org) then
    raise exception 'The expected legal entity for org 180 was not found. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_1010 and account_code = '1010' and reconciliation_required = true and control_account = false) then
    raise exception 'Account 1010 no longer matches what this fixture expects. Re-verify before applying.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_1100 and account_code = '1100') then
    raise exception 'Account 1100 (Accounts Receivable) not found at the expected id.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_2000 and account_code = '2000') then
    raise exception 'Account 2000 (Accounts Payable) not found at the expected id.';
  end if;
  if exists (select 1 from mfin.bank_account where organization_id = v_org) then
    raise exception 'org 180 already has a bank_account. This fixture was already applied, or something else got there first. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.journal_entry where organization_id = v_org and source_document_type = 'TEST_FIXTURE') then
    raise exception 'org 180 already has TEST_FIXTURE journal entries. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_write_journal') then
    raise exception 'mfin.fn_mfin_write_journal not found. Re-verify before applying.';
  end if;
  if not exists (
    select 1 from mfin.accounting_period ap
    join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
    join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
    where fc.legal_entity_id = v_entity and ap.status_code = 'OPEN' and '2026-02-15'::date between ap.start_date and ap.end_date
  ) then
    raise exception 'Feb 2026 is not an OPEN period for org 180''s legal entity. Re-verify before applying — the fixture dates assume it is.';
  end if;
end $$;

-- ============================================================================
-- PART 1b — Schema drift guard for the two statement tables (added after the
-- first C8 attempt hit a NOT NULL on duplicate_hash). Reads the catalog only.
-- ============================================================================
do $$
declare
  -- Keep these two lists identical to the column lists of the PART 3 and PART 4 inserts.
  v_stmt_cols text[] := array['id', 'organization_id', 'legal_entity_id', 'bank_account_id', 'period_from', 'period_to',
                              'opening_balance', 'closing_balance', 'source_file_name', 'line_count', 'status',
                              'imported_by', 'imported_at', 'created_by', 'updated_by'];
  v_line_cols text[] := array['id', 'organization_id', 'statement_id', 'bank_account_id', 'line_number', 'posting_date',
                              'description', 'reference', 'amount', 'direction', 'running_balance', 'status',
                              'created_by', 'updated_by', 'duplicate_hash'];
  v_missing text;
begin
  select string_agg(c.table_name || '.' || c.column_name, ', ' order by c.table_name, c.ordinal_position) into v_missing
  from information_schema.columns c
  where c.table_schema = 'mfin'
    and c.table_name in ('bank_statement', 'bank_statement_line')
    and c.is_nullable = 'NO'
    and c.column_default is null
    and c.is_identity = 'NO'
    and c.is_generated = 'NEVER'
    and not (c.column_name = any (case c.table_name when 'bank_statement' then v_stmt_cols else v_line_cols end));
  if v_missing is not null then
    raise exception 'C8 preflight (schema drift): NOT NULL column(s) with no default that this fixture does not supply: %. Nothing was changed.', v_missing;
  end if;

  if not exists (select 1 from information_schema.columns
                 where table_schema = 'mfin' and table_name = 'bank_statement_line' and column_name = 'duplicate_hash') then
    raise exception 'C8 preflight (schema drift): mfin.bank_statement_line.duplicate_hash not found. Nothing was changed.';
  end if;

  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_import_bank_statement'
      and p.prosrc ilike '%duplicate_hash%' and p.prosrc ilike '%md5(%'
  ) then
    raise exception 'C8 preflight (schema drift): mfin.fn_mfin_import_bank_statement is missing or no longer builds duplicate_hash with md5(). Re-read its body before applying — this fixture copies its formula. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — mfin.bank_account.
-- ============================================================================
insert into mfin.bank_account (
  id, organization_id, legal_entity_id, owner_type, account_code, account_holder_name, bank_name,
  account_number_enc, account_number_last4, number_fingerprint, account_type, currency_code,
  gl_account_id, opened_date, status, is_default, created_by, updated_by
)
select
  '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid, 180, '2a73015d-b293-4962-abba-4204b67b9cb8'::uuid, 'ORGANIZATION',
  'BANK-1010-TEST', 'AMAZON 001 (Test Fixture — not a real account)', 'TEST FIXTURE BANK (not a real institution)',
  convert_to('TEST-FIXTURE-NO-REAL-ACCOUNT-NUMBER', 'UTF8'), '0000', 'TEST-FIXTURE-1010-AMZ001', 'CHECKING', 'INR',
  'e7879073-9e10-49a5-8978-2ba64d94f89c'::uuid, '2026-01-01'::date, 'ACTIVE', true,
  ur.auth_user_id, ur.auth_user_id
from admin.user_role ur where ur.organization_id = 180 and ur.status = true order by ur.auth_user_id limit 1;

comment on column mfin.bank_account.account_number_enc is
  'For bank_account id 0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001 (the P7A test fixture on org 180): this is a plain placeholder byte string, NOT run through the real encryption pipeline. It will not decrypt to anything. Every other row''s value is real encrypted data.';

-- ============================================================================
-- PART 3 — mfin.bank_statement.
-- ============================================================================
insert into mfin.bank_statement (
  id, organization_id, legal_entity_id, bank_account_id, period_from, period_to,
  opening_balance, closing_balance, source_file_name, line_count, status,
  imported_by, imported_at, created_by, updated_by
)
select
  '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid, 180, '2a73015d-b293-4962-abba-4204b67b9cb8'::uuid,
  '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid, '2026-02-01'::date, '2026-02-28'::date,
  50000.00, 65500.00, 'TEST FIXTURE — no real source file', 4, 'IMPORTED',
  ur.auth_user_id, now(), ur.auth_user_id, ur.auth_user_id
from admin.user_role ur where ur.organization_id = 180 and ur.status = true order by ur.auth_user_id limit 1;

-- ============================================================================
-- PART 4 — mfin.bank_statement_line. Opening 50,000.00 + (25,000 - 12,000 - 500 + 3,000) = 65,500.00.
-- Amounts are signed the way the import stores them: money in > 0 / 'IN', money out < 0 / 'OUT'.
-- duplicate_hash follows mfin.fn_mfin_import_bank_statement (see the REVISION note in the header);
-- the occurrence suffix is row_number() over the identical (account, date, amount, reference,
-- description) tuple, ordered by line_number. org 180 has no earlier lines on this account, so
-- numbering starts at 1 here exactly as it would in the import.
-- ============================================================================
insert into mfin.bank_statement_line (
  id, organization_id, statement_id, bank_account_id, line_number, posting_date, description, reference,
  amount, direction, running_balance, status, created_by, updated_by, duplicate_hash
)
select v, 180, '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid, acct,
       n, d, desc_, ref_, amt, dir, bal, 'UNMATCHED', actor, actor,
       md5(acct::text || '|' || d::text || '|' || round(amt, 2)::text || '|' ||
           lower(coalesce(ref_, '')) || '|' || lower(coalesce(desc_, '')) || '|' ||
           (row_number() over (partition by acct, d, round(amt, 2), lower(coalesce(ref_, '')), lower(coalesce(desc_, ''))
                               order by n))::text)
from (
  select
    '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0011'::uuid as v, 1 as n, '2026-02-03'::date as d,
    'TEST FIXTURE — simulated customer receipt' as desc_, 'TESTREF-0001' as ref_,
    25000.00 as amt, 'IN' as dir, 75000.00 as bal
  union all
  select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0012'::uuid, 2, '2026-02-10'::date,
    'TEST FIXTURE — simulated vendor payment', 'TESTREF-0002',
    -12000.00, 'OUT', 63000.00
  union all
  select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0013'::uuid, 3, '2026-02-18'::date,
    'TEST FIXTURE — simulated bank charge (deliberately left unmatched, for exception testing)', 'TESTREF-0003',
    -500.00, 'OUT', 62500.00
  union all
  select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0014'::uuid, 4, '2026-02-25'::date,
    'TEST FIXTURE — simulated unidentified deposit (deliberately left unmatched, for exception testing)', 'TESTREF-0004',
    3000.00, 'IN', 65500.00
) lines
cross join (select '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'::uuid as acct) k
cross join (select ur.auth_user_id as actor from admin.user_role ur where ur.organization_id = 180 and ur.status = true order by ur.auth_user_id limit 1) a;

-- ============================================================================
-- PART 5 — the GL side of lines 1 and 2, posted exactly as the app would.
-- ============================================================================
do $$
declare
  v_org bigint := 180;
  v_book uuid := '6cc7b510-bfda-4f98-a08b-7ad9a7ed4683';
  v_actor uuid;
  v_number text;
  v_je uuid;
begin
  select ur.auth_user_id into v_actor from admin.user_role ur where ur.organization_id = v_org and ur.status = true order by ur.auth_user_id limit 1;

  -- Line 1's GL side: debit bank (1010), credit Accounts Receivable (1100) — simulating
  -- a receipt hitting the bank account directly, without a real mfin.receipt row (this
  -- is a GL-level fixture for matching, not an AR workflow test).
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', '2026-02-03'::date);
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, '2026-02-03'::date, v_number, 'GL', 'TEST_FIXTURE',
    'TEST FIXTURE — P7A reconciliation fixture, GL side of statement line 1',
    jsonb_build_array(
      jsonb_build_object('a', 'e7879073-9e10-49a5-8978-2ba64d94f89c', 'd', 'TEST FIXTURE receipt', 'dr', 25000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', '5f225aca-7e04-4309-9bcc-0a176885ecdb', 'd', 'TEST FIXTURE receipt', 'dr', 0, 'cr', 25000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );

  -- Line 2's GL side: credit bank (1010), debit Accounts Payable (2000).
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', '2026-02-10'::date);
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, '2026-02-10'::date, v_number, 'GL', 'TEST_FIXTURE',
    'TEST FIXTURE — P7A reconciliation fixture, GL side of statement line 2',
    jsonb_build_array(
      jsonb_build_object('a', '5b765939-4da6-4e56-a967-ad139b1b95d9', 'd', 'TEST FIXTURE payment', 'dr', 12000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', 'e7879073-9e10-49a5-8978-2ba64d94f89c', 'd', 'TEST FIXTURE payment', 'dr', 0, 'cr', 12000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );
end $$;

-- ============================================================================
-- PART 6 — Closing assertions.
-- ============================================================================
-- NOTE: this deliberately does NOT call mfin.fn_mfin_bank_book_balance or
-- fn_mfin_bank_gl_balance here — both go through fn_mfin_write_org, which
-- requires auth.uid() to be set and raises "Not authenticated" otherwise.
-- Run from the Supabase SQL Editor (no JWT, no auth.uid()), either call
-- would fail this whole transaction for a reason that has nothing to do
-- with whether the fixture is correct. The balance is computed directly
-- here, the same arithmetic those functions do, with no privilege check —
-- appropriate for an administrative seed script, not for the functions
-- themselves. Once applied, you (or the app, once authenticated) can call
-- both functions directly to see them agree: 13000.00 either way.
do $$
declare v_bal numeric; v_lines int; v_journals int; v_bad text; v_net numeric;
begin
  select count(*) into v_lines from mfin.bank_statement_line where statement_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid;
  if v_lines <> 4 then raise exception 'Expected 4 statement lines, found %.', v_lines; end if;

  -- No null duplicate_hash, each stored hash equals the import formula recomputed
  -- from the stored columns, and sign matches direction on every line.
  select string_agg('line ' || line_number || ': ' || problem, '; ' order by line_number) into v_bad
  from (
    select line_number,
           case
             when duplicate_hash is null then 'duplicate_hash is null'
             when duplicate_hash <> expected_hash then 'duplicate_hash does not match the import formula'
             when not ((amount > 0 and direction = 'IN') or (amount < 0 and direction = 'OUT'))
               then 'amount ' || amount || ' does not match direction ' || coalesce(direction, 'null')
           end as problem
    from (
      select bsl.line_number, bsl.duplicate_hash, bsl.amount, bsl.direction,
             md5(bsl.bank_account_id::text || '|' || bsl.posting_date::text || '|' || round(bsl.amount, 2)::text || '|' ||
                 lower(coalesce(bsl.reference, '')) || '|' || lower(coalesce(bsl.description, '')) || '|' ||
                 (row_number() over (partition by bsl.bank_account_id, bsl.posting_date, round(bsl.amount, 2),
                                                  lower(coalesce(bsl.reference, '')), lower(coalesce(bsl.description, ''))
                                     order by bsl.line_number))::text) as expected_hash
      from mfin.bank_statement_line bsl
      where bsl.statement_id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid
    ) h
  ) p
  where problem is not null;
  if v_bad is not null then raise exception 'Fixture statement lines failed the hash/sign check: %.', v_bad; end if;

  select bs.opening_balance + coalesce(sum(bsl.amount), 0) - bs.closing_balance into v_net
  from mfin.bank_statement bs left join mfin.bank_statement_line bsl on bsl.statement_id = bs.id
  where bs.id = '0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0002'::uuid
  group by bs.opening_balance, bs.closing_balance;
  if v_net is distinct from 0 then
    raise exception 'opening_balance + sum(signed amount) differs from closing_balance by %.', v_net;
  end if;

  select count(*) into v_journals from mfin.journal_entry where organization_id = 180 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED';
  if v_journals <> 2 then raise exception 'Expected 2 posted TEST_FIXTURE journals, found %.', v_journals; end if;

  select coalesce(sum(l.debit_amount - l.credit_amount), 0) into v_bal
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where l.account_id = 'e7879073-9e10-49a5-8978-2ba64d94f89c'::uuid and je.organization_id = 180 and je.status_code = 'POSTED' and je.journal_date <= '2026-02-28'::date;

  raise notice 'Fixture applied. bank_account 0fcb7a1a...0001, bank_statement 0fcb7a1a...0002 (4 lines, 2 posted/matched-by-construction, 2 deliberately unmatched). GL 1010 balance as of 2026-02-28 = % (expected 13000.00 = 25000 debit - 12000 credit). Once you have an authenticated session, mfin.fn_mfin_bank_book_balance(''0fcb7a1a-b7a0-4f1e-9b1b-1a7a3f0a0001'',''2026-02-28'') and mfin.fn_mfin_bank_gl_balance(same args + the book id) should both return this same number — that agreement is P7A''s own test.', v_bal;
  if v_bal <> 13000.00 then
    raise exception 'GL 1010''s balance came out to % instead of the expected 13000.00 — the two posted journals did not land as intended.', v_bal;
  end if;
end $$;

commit;

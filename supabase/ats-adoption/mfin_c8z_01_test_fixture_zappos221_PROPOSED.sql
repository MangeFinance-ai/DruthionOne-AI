-- Druthion One / MFin — C8z: reconciliation test fixture for Zappos (Test), organization 221.
-- The C8 fixture (mfin_p7a_02, AMAZON 001 / org 180) rebuilt for org 221. C8 stays as it is.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c8z_01_test_fixture_zappos221_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHAT THIS ADDS (TEST FIXTURE DATA, not a real bank account)
-- ============================================================================
--   one bank_account      22100000-c8c8-4c8c-8c8c-000000000001 on GL 1010, INR
--   one bank_statement    22100000-c8c8-4c8c-8c8c-000000000002, Feb 2026,
--                         opening 50,000.00 / closing 65,500.00
--   four statement lines  ...0011  +25,000.00  2026-02-03  TESTREF-0001  (GL side posted below)
--                         ...0012  -12,000.00  2026-02-10  TESTREF-0002  (GL side posted below)
--                         ...0013     -500.00  2026-02-18  TESTREF-0003  (bank charge, left unmatched)
--                         ...0014   +3,000.00  2026-02-25  TESTREF-0004  (unidentified deposit, left unmatched)
--   two POSTED journals   source TEST_FIXTURE, prefix TST, through fn_mfin_write_journal:
--                         2026-02-03 Dr 1010 / Cr 1100 25,000.00
--                         2026-02-10 Dr 2000 / Cr 1010 12,000.00
-- These ids are the ones mfin_c11_01_matching_engine_TEST.sql uses for target ZAPPOS.
-- Expected C11 TEST result: lines 1-2 CONFIRMED by R2, lines 3-4 unmatched.
--
-- No opening-balance journal: the statement's 50,000.00 opening is not on GL 1010, so
-- a C11 summary shows difference 50,000.00. That journal waits for the opening-balance
-- (baseline) rule; it is deliberately not in this file.
--
-- ============================================================================
-- IDS (owner's read-only readiness result, 2026-10-23: all OK)
-- ============================================================================
--   organization      221 ZAPPOS-T01
--   legal entity      d08c721c-7eb2-4965-b9fd-a98f20d15bbf (INR)
--   PRIMARY book      fadd25f8-05f4-4574-b5bf-42ee95c8410d (INR)
--   chart of accounts 8588e1f4-2e05-4dd8-b3c9-4d9c0fc0022b (SIMPLE-IT-CONSULTING)
--   1010              b9614e46-9ea5-498e-a5d4-955bf1d6a98c  reconciliation_required, not control
--   1100              c996ba31-5855-40d2-bab1-39f22a45a65c
--   2000              78d0e933-387d-42ae-a6f4-20a7026e7abc
--   actor             riley.testadmin@amazon.com, auth id 7529aa5b-51d7-46d1-9c82-f226f33fd72a
-- PART 1 re-checks every one of these before anything is written.
--
-- ============================================================================
-- CARRIED OVER FROM C8, AND WHAT IS DIFFERENT
-- ============================================================================
--   - duplicate_hash is built exactly as mfin.fn_mfin_import_bank_statement builds it:
--       md5(bank_account_id || '|' || posting_date || '|' || round(amount,2) || '|' ||
--           lower(coalesce(reference,'')) || '|' || lower(coalesce(description,'')) || '|' || occurrence)
--   - amounts are signed (money in > 0 / IN, money out < 0 / OUT);
--   - a schema drift guard stops, with nothing written, on any NOT NULL column without a
--     default that this file does not supply;
--   - nothing here calls a function that reads auth.uid(), and nothing reads
--     admin.app_user, admin.user_context or admin.user_organization (they do not exist live);
--   - the actor is a fixed, named user (Riley), checked to exist in auth.users and to hold
--     an active role in org 221, instead of C8's "first user_role by id";
--   - the closing balance check counts only this fixture's TEST_FIXTURE journals on 1010
--     (+13,000.00), so other activity on 1010 in org 221 cannot make it fail;
--   - unlike C8 it does NOT run `comment on column mfin.bank_account.account_number_enc`:
--     a column comment is global, and C8's comment (which names C8's account) would be
--     overwritten. account_number_enc here is likewise a placeholder byte string, not
--     encrypted data, and will not decrypt to anything.
--
-- ⚠️ THIS FILE WRITES DATA to the real org 221. The two journals are posted, and posted
--    journals are immutable (mfin_p2_04): the rollback removes the bank-side rows but can
--    only report the journals, which come out by reversal (fn_mfin_reverse_journal).
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- The file ends with a SELECT after COMMIT, so the SQL Editor shows one result row:
--   bank_accounts | lines | fixture_journals | outcome ('C8z LIVE' when all three are as expected)
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_org bigint := 221;
  v_entity uuid := 'd08c721c-7eb2-4965-b9fd-a98f20d15bbf';
  v_book uuid := 'fadd25f8-05f4-4574-b5bf-42ee95c8410d';
  v_chart uuid := '8588e1f4-2e05-4dd8-b3c9-4d9c0fc0022b';
  v_acct_1010 uuid := 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c';
  v_acct_1100 uuid := 'c996ba31-5855-40d2-bab1-39f22a45a65c';
  v_acct_2000 uuid := '78d0e933-387d-42ae-a6f4-20a7026e7abc';
  v_actor uuid := '7529aa5b-51d7-46d1-9c82-f226f33fd72a';
begin
  if not exists (select 1 from admin.organization where organization_id = v_org and organization_code = 'ZAPPOS-T01' and status = true) then
    raise exception 'C8z preflight: organization 221 is not ZAPPOS-T01 / not active. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.legal_entity where id = v_entity and organization_id = v_org) then
    raise exception 'C8z preflight: legal entity d08c721c-... not found in org 221. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.accounting_book where id = v_book and organization_id = v_org and legal_entity_id = v_entity
                 and book_type = 'PRIMARY' and status = 'ACTIVE' and functional_currency_code = 'INR') then
    raise exception 'C8z preflight: the ACTIVE PRIMARY INR book fadd25f8-... for that legal entity was not found. Nothing was changed.';
  end if;
  if (select count(*) from mfin.accounting_book where organization_id = v_org and legal_entity_id = v_entity
      and book_type = 'PRIMARY' and status = 'ACTIVE') <> 1 then
    raise exception 'C8z preflight: org 221''s legal entity must have exactly one ACTIVE PRIMARY book (C11 RCN-001). Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.chart_of_accounts where id = v_chart and legal_entity_id = v_entity and status = 'ACTIVE') then
    raise exception 'C8z preflight: chart of accounts 8588e1f4-... is not the ACTIVE chart of that legal entity. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_1010 and chart_of_accounts_id = v_chart and account_code = '1010'
                 and reconciliation_required = true and control_account = false) then
    raise exception 'C8z preflight: account 1010 (b9614e46-...) is not in that chart with reconciliation_required = true and control_account = false. Nothing was changed; this file does not alter accounts.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_1100 and chart_of_accounts_id = v_chart and account_code = '1100') then
    raise exception 'C8z preflight: account 1100 (c996ba31-...) not found in that chart. Nothing was changed.';
  end if;
  if not exists (select 1 from mfin.account where id = v_acct_2000 and chart_of_accounts_id = v_chart and account_code = '2000') then
    raise exception 'C8z preflight: account 2000 (78d0e933-...) not found in that chart. Nothing was changed.';
  end if;
  if not exists (select 1 from auth.users where id = v_actor and lower(email) = 'riley.testadmin@amazon.com') then
    raise exception 'C8z preflight: auth user 7529aa5b-... (riley.testadmin@amazon.com) not found. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.user_role where auth_user_id = v_actor and organization_id = v_org and status = true) then
    raise exception 'C8z preflight: Riley holds no active role in org 221. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.bank_account where organization_id = v_org) then
    raise exception 'C8z preflight: org 221 already has a bank_account. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.journal_entry where organization_id = v_org and source_document_type = 'TEST_FIXTURE') then
    raise exception 'C8z preflight: org 221 already has TEST_FIXTURE journals. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001')
     or exists (select 1 from mfin.bank_statement where id = '22100000-c8c8-4c8c-8c8c-000000000002')
     or exists (select 1 from mfin.bank_statement_line where id in ('22100000-c8c8-4c8c-8c8c-000000000011', '22100000-c8c8-4c8c-8c8c-000000000012',
                                                                   '22100000-c8c8-4c8c-8c8c-000000000013', '22100000-c8c8-4c8c-8c8c-000000000014')) then
    raise exception 'C8z preflight: a fixture id 22100000-c8c8-... is already in use. Nothing was changed.';
  end if;
  if not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_write_journal')
     or not exists (select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'mfin' and p.proname = 'fn_mfin_next_journal_number') then
    raise exception 'C8z preflight: mfin.fn_mfin_write_journal / fn_mfin_next_journal_number not found. Nothing was changed.';
  end if;
  if not exists (
    select 1 from mfin.accounting_period ap
    join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
    join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
    where fc.legal_entity_id = v_entity and ap.status_code = 'OPEN' and date '2026-02-01' >= ap.start_date and date '2026-02-28' <= ap.end_date
  ) then
    raise exception 'C8z preflight: Feb 2026 is not inside one OPEN period for org 221''s legal entity. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1b — Schema drift guard for the two statement tables (catalog only).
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
    raise exception 'C8z preflight (schema drift): NOT NULL column(s) with no default that this fixture does not supply: %. Nothing was changed.', v_missing;
  end if;
  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_import_bank_statement'
      and p.prosrc ilike '%duplicate_hash%' and p.prosrc ilike '%md5(%'
  ) then
    raise exception 'C8z preflight (schema drift): mfin.fn_mfin_import_bank_statement is missing or no longer builds duplicate_hash with md5(). Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — mfin.bank_account.
-- ============================================================================
insert into mfin.bank_account (
  id, organization_id, legal_entity_id, owner_type, account_code, account_holder_name, bank_name,
  account_number_enc, account_number_last4, number_fingerprint, account_type, currency_code,
  gl_account_id, opened_date, status, is_default, created_by, updated_by
) values (
  '22100000-c8c8-4c8c-8c8c-000000000001', 221, 'd08c721c-7eb2-4965-b9fd-a98f20d15bbf', 'ORGANIZATION',
  'BANK-1010-TEST', 'Zappos (Test) (Test Fixture — not a real account)', 'TEST FIXTURE BANK (not a real institution)',
  convert_to('TEST-FIXTURE-NO-REAL-ACCOUNT-NUMBER', 'UTF8'), '0000', 'TEST-FIXTURE-1010-ZAP221', 'CHECKING', 'INR',
  'b9614e46-9ea5-498e-a5d4-955bf1d6a98c', '2026-01-01', 'ACTIVE', true,
  '7529aa5b-51d7-46d1-9c82-f226f33fd72a', '7529aa5b-51d7-46d1-9c82-f226f33fd72a'
);

-- ============================================================================
-- PART 3 — mfin.bank_statement.
-- ============================================================================
insert into mfin.bank_statement (
  id, organization_id, legal_entity_id, bank_account_id, period_from, period_to,
  opening_balance, closing_balance, source_file_name, line_count, status,
  imported_by, imported_at, created_by, updated_by
) values (
  '22100000-c8c8-4c8c-8c8c-000000000002', 221, 'd08c721c-7eb2-4965-b9fd-a98f20d15bbf',
  '22100000-c8c8-4c8c-8c8c-000000000001', '2026-02-01', '2026-02-28',
  50000.00, 65500.00, 'TEST FIXTURE — no real source file', 4, 'IMPORTED',
  '7529aa5b-51d7-46d1-9c82-f226f33fd72a', now(), '7529aa5b-51d7-46d1-9c82-f226f33fd72a', '7529aa5b-51d7-46d1-9c82-f226f33fd72a'
);

-- ============================================================================
-- PART 4 — mfin.bank_statement_line. Opening 50,000.00 + (25,000 - 12,000 - 500 + 3,000) = 65,500.00.
-- Signed amounts; duplicate_hash as fn_mfin_import_bank_statement builds it, the occurrence
-- suffix being row_number() over the identical (account, date, amount, reference,
-- description) tuple. Org 221 has no earlier lines on this account, so it starts at 1.
-- ============================================================================
insert into mfin.bank_statement_line (
  id, organization_id, statement_id, bank_account_id, line_number, posting_date, description, reference,
  amount, direction, running_balance, status, created_by, updated_by, duplicate_hash
)
select v, 221, '22100000-c8c8-4c8c-8c8c-000000000002'::uuid, acct,
       n, d, desc_, ref_, amt, dir, bal, 'UNMATCHED', actor, actor,
       md5(acct::text || '|' || d::text || '|' || round(amt, 2)::text || '|' ||
           lower(coalesce(ref_, '')) || '|' || lower(coalesce(desc_, '')) || '|' ||
           (row_number() over (partition by acct, d, round(amt, 2), lower(coalesce(ref_, '')), lower(coalesce(desc_, ''))
                               order by n))::text)
from (
  select '22100000-c8c8-4c8c-8c8c-000000000011'::uuid as v, 1 as n, '2026-02-03'::date as d,
    'TEST FIXTURE — simulated customer receipt' as desc_, 'TESTREF-0001' as ref_,
    25000.00 as amt, 'IN' as dir, 75000.00 as bal
  union all
  select '22100000-c8c8-4c8c-8c8c-000000000012'::uuid, 2, '2026-02-10'::date,
    'TEST FIXTURE — simulated vendor payment', 'TESTREF-0002',
    -12000.00, 'OUT', 63000.00
  union all
  select '22100000-c8c8-4c8c-8c8c-000000000013'::uuid, 3, '2026-02-18'::date,
    'TEST FIXTURE — simulated bank charge (deliberately left unmatched, for exception testing)', 'TESTREF-0003',
    -500.00, 'OUT', 62500.00
  union all
  select '22100000-c8c8-4c8c-8c8c-000000000014'::uuid, 4, '2026-02-25'::date,
    'TEST FIXTURE — simulated unidentified deposit (deliberately left unmatched, for exception testing)', 'TESTREF-0004',
    3000.00, 'IN', 65500.00
) lines
cross join (select '22100000-c8c8-4c8c-8c8c-000000000001'::uuid as acct,
                   '7529aa5b-51d7-46d1-9c82-f226f33fd72a'::uuid as actor) k;

-- ============================================================================
-- PART 5 — the GL side of lines 1 and 2, posted exactly as the app would.
-- ============================================================================
do $$
declare
  v_org bigint := 221;
  v_book uuid := 'fadd25f8-05f4-4574-b5bf-42ee95c8410d';
  v_actor uuid := '7529aa5b-51d7-46d1-9c82-f226f33fd72a';
  v_number text;
  v_je uuid;
begin
  -- Line 1's GL side: Dr bank 1010 / Cr Accounts Receivable 1100 (a GL-level fixture, not an AR workflow).
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', '2026-02-03'::date);
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, '2026-02-03'::date, v_number, 'GL', 'TEST_FIXTURE',
    'TEST FIXTURE — C8z reconciliation fixture, GL side of statement line 1',
    jsonb_build_array(
      jsonb_build_object('a', 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c', 'd', 'TEST FIXTURE receipt', 'dr', 25000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', 'c996ba31-5855-40d2-bab1-39f22a45a65c', 'd', 'TEST FIXTURE receipt', 'dr', 0, 'cr', 25000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );

  -- Line 2's GL side: Dr Accounts Payable 2000 / Cr bank 1010.
  v_number := mfin.fn_mfin_next_journal_number(v_org, 'TST', '2026-02-10'::date);
  v_je := mfin.fn_mfin_write_journal(
    v_org, v_book, '2026-02-10'::date, v_number, 'GL', 'TEST_FIXTURE',
    'TEST FIXTURE — C8z reconciliation fixture, GL side of statement line 2',
    jsonb_build_array(
      jsonb_build_object('a', '78d0e933-387d-42ae-a6f4-20a7026e7abc', 'd', 'TEST FIXTURE payment', 'dr', 12000.00, 'cr', 0, 'c', null, 'v', null, 'p', null),
      jsonb_build_object('a', 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c', 'd', 'TEST FIXTURE payment', 'dr', 0, 'cr', 12000.00, 'c', null, 'v', null, 'p', null)
    ),
    v_actor, false
  );
end $$;

-- ============================================================================
-- PART 6 — Closing assertions. Table reads only; nothing reads auth.uid().
-- ============================================================================
do $$
declare v_lines int; v_journals int; v_fixture_bal numeric; v_total_bal numeric; v_bad text; v_net numeric;
begin
  select count(*) into v_lines from mfin.bank_statement_line where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002';
  if v_lines <> 4 then raise exception 'Expected 4 statement lines, found %.', v_lines; end if;

  -- No null duplicate_hash, each stored hash equals the import formula recomputed from the
  -- stored columns, and sign matches direction on every line.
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
      where bsl.statement_id = '22100000-c8c8-4c8c-8c8c-000000000002'
    ) h
  ) p
  where problem is not null;
  if v_bad is not null then raise exception 'Fixture statement lines failed the hash/sign check: %.', v_bad; end if;

  select bs.opening_balance + coalesce(sum(bsl.amount), 0) - bs.closing_balance into v_net
  from mfin.bank_statement bs left join mfin.bank_statement_line bsl on bsl.statement_id = bs.id
  where bs.id = '22100000-c8c8-4c8c-8c8c-000000000002'
  group by bs.opening_balance, bs.closing_balance;
  if v_net is distinct from 0 then
    raise exception 'opening_balance + sum(signed amount) differs from closing_balance by %.', v_net;
  end if;

  select count(*) into v_journals from mfin.journal_entry
  where organization_id = 221 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED';
  if v_journals <> 2 then raise exception 'Expected 2 posted TEST_FIXTURE journals in org 221, found %.', v_journals; end if;

  select coalesce(sum(l.debit_amount - l.credit_amount), 0) into v_fixture_bal
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where l.account_id = 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c' and je.organization_id = 221
    and je.source_document_type = 'TEST_FIXTURE' and je.status_code = 'POSTED';
  if v_fixture_bal <> 13000.00 then
    raise exception 'The two TEST_FIXTURE journals put % on GL 1010 instead of +13,000.00.', v_fixture_bal;
  end if;

  select coalesce(sum(l.debit_amount - l.credit_amount), 0) into v_total_bal
  from mfin.journal_entry_line l join mfin.journal_entry je on je.id = l.journal_entry_id
  where l.account_id = 'b9614e46-9ea5-498e-a5d4-955bf1d6a98c' and je.organization_id = 221
    and je.status_code = 'POSTED' and je.journal_date <= '2026-02-28'::date;
  raise notice 'C8z applied: bank_account 22100000-...0001, statement 22100000-...0002 (4 lines), 2 TEST_FIXTURE journals (+13,000.00 on 1010). GL 1010 balance in org 221 as of 2026-02-28, all postings: %.', v_total_bal;
end $$;

commit;

-- The outcome, as the SQL Editor's result row (read-only, after COMMIT).
select (select count(*) from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001' and organization_id = 221) as bank_accounts,
       (select count(*) from mfin.bank_statement_line where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002') as lines,
       (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED') as fixture_journals,
       case when (select count(*) from mfin.bank_account where id = '22100000-c8c8-4c8c-8c8c-000000000001' and organization_id = 221) = 1
             and (select count(*) from mfin.bank_statement_line where statement_id = '22100000-c8c8-4c8c-8c8c-000000000002') = 4
             and (select count(*) from mfin.journal_entry where organization_id = 221 and source_document_type = 'TEST_FIXTURE' and status_code = 'POSTED') = 2
            then 'C8z LIVE' else 'C8z NOT LIVE' end as outcome;

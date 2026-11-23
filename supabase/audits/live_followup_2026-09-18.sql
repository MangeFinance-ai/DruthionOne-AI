-- Druthion One -- follow-up reads after the master-data contract audit.
--
-- ============================================================================
-- ⚠️ READ-ONLY. THREE SELECTS. NOTHING HERE WRITES.
-- ============================================================================
-- The one corrective UPDATE this session identified is deliberately NOT in this
-- file. It is quoted in `claude/live-audit-followup.md` §6 for review, and it
-- must be run knowingly, by a person, after the value has been decided.
--
-- Run each section on its own -- the Supabase SQL Editor shows the LAST result
-- set for a multi-statement script.
-- ============================================================================


-- ── 1. THE SUSPICIOUS document_sequence ROW ─────────────────────────────────
--
-- The audit reported exactly one row, with `reset_frequency = '5'`.
--
-- ⚠️ `fn_mfin_issue_document_number` uppercases and trims the value and then
--    fails closed on anything that is not YEARLY or NEVER. `'5'` survives both
--    transforms unchanged and matches neither, so this scheme numbers NOTHING
--    while displaying as a healthy ACTIVE row.
--
-- `usable` below applies the function's own four-part lookup plus both of its
-- refusals, so the answer is the function's, not this file's opinion.
select
  ds.id,
  ds.document_type_code,
  ds.organization_id,
  ds.legal_entity_id,
  ds.fiscal_year_id,
  fy.fiscal_year_name,
  fy.start_date                       as fiscal_year_start,   -- the YEARLY component
  le.legal_name,
  ds.prefix,
  ds.suffix,
  ds.next_number,
  ds.padding_length,
  ds.reset_frequency,
  ds.status,
  case
    when ds.legal_entity_id is null              then 'UNUSABLE: legal_entity_id is NULL, the lookup can never match'
    when ds.fiscal_year_id is null               then 'UNUSABLE: fiscal_year_id is NULL, the lookup can never match'
    when coalesce(ds.status, '') <> 'ACTIVE'     then 'REFUSED: status is not exactly ACTIVE'
    when upper(btrim(coalesce(ds.reset_frequency, ''))) not in ('YEARLY', 'NEVER')
                                                 then 'REFUSED: reset_frequency is not YEARLY or NEVER'
    when ds.next_number is null                  then 'REFUSED: next_number is NULL, so next_number + 1 is NULL'
    else 'USABLE'
  end                                 as usable
from druthion_test.document_sequence ds
left join druthion_test.fiscal_year  fy on fy.id = ds.fiscal_year_id
left join druthion_test.legal_entity le on le.id = ds.legal_entity_id
order by ds.document_type_code;


-- ── 2. THE ACCOUNTING PERIOD THAT ALREADY EXISTS ────────────────────────────
--
-- The audit reported `accounting_period` = 1 row, so one was created live.
-- ⚠️ WHAT MATTERS IS WHETHER IT COVERS THE INVOICE DATE. An invoice is filed
--    into a period, and a period that ended last month cannot receive today's.
select
  ap.id,
  ap.period_number,
  ap.period_name,
  ap.start_date,
  ap.end_date,
  ap.status,
  ap.status_code,                     -- expected NULL; the lifecycle is undefined
  ap.opened_at,                       -- expected NULL
  ap.closed_at,                       -- expected NULL
  ap.fiscal_year_id,
  fy.fiscal_year_name,
  fy.start_date                       as fiscal_year_start,
  fy.end_date                         as fiscal_year_end,
  fc.calendar_name,
  fc.legal_entity_id                  as calendar_legal_entity_id,
  current_date between ap.start_date and ap.end_date as covers_today
from druthion_test.accounting_period ap
left join druthion_test.fiscal_year     fy on fy.id = ap.fiscal_year_id
left join druthion_test.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
order by ap.start_date;


-- ── 3. THE TWO ACCOUNTS, AGAINST THE AR/AP FILTER ───────────────────────────
--
-- Live distinct `account_type_code`: 'Asset' and 'Revenue'. The AR picker
-- matches REVENUE* / INCOME* case-insensitively, so 'Revenue' qualifies.
--
-- ⚠️ CLASSIFICATION IS STILL UNDER-SPECIFIED. There is no CHECK constraint and
--    no lookup FK on this column, so 'Revenue' is a value somebody typed, not a
--    value the database permits. `would_be_offered_as` states what the CURRENT
--    frontend filter does with each row -- including that a NULL type is
--    offered on BOTH sides, which is how a bank account can appear as Revenue.
select
  a.account_code,
  a.account_name,
  a.account_type_code,
  a.normal_balance_code,
  a.allow_posting,
  a.status,
  coa.coa_name,
  coa.legal_entity_id                 as chart_legal_entity_id,
  case
    when a.status <> 'ACTIVE'          then 'hidden: not ACTIVE'
    when a.allow_posting is false      then 'hidden: allow_posting is false'
    when a.account_type_code is null   then 'BOTH AR and AP -- untyped rows are offered on both sides'
    when upper(btrim(a.account_type_code)) like 'REVENUE%'
      or upper(btrim(a.account_type_code)) like 'INCOME%'  then 'AR (Revenue account)'
    when upper(btrim(a.account_type_code)) like 'EXPENSE%'
      or upper(btrim(a.account_type_code)) like 'ASSET%'
      or upper(btrim(a.account_type_code)) like 'COST%'    then 'AP (Expense or asset account)'
    else 'NEITHER -- offered nowhere'
  end                                 as would_be_offered_as
from druthion_test.account a
left join druthion_test.chart_of_accounts coa on coa.id = a.chart_of_accounts_id
order by a.account_code;

-- P12 — READ-ONLY. Which journals put a balance on the AR / AP control accounts WITHOUT being an AR / AP document's own
-- posting. Run in the Supabase SQL Editor any time; it changes nothing.
--
-- Answers P12-003 (organization 181: migrated balances with no open documents) and P12-004 (organizations 180 / 221:
-- TEST_FIXTURE journals) from the journals themselves. One row per organization, book, side (AR / AP) and
-- source_document_type, POSTED journals as of the organization's today, with:
--   journals, lines            how many
--   net_on_control             Σ(debit − credit) for AR, Σ(credit − debit) for AP — the part of the control balance
--                              that no open invoice / bill / unapplied receipt or payment can ever explain
--   first_date, last_date      the journal dates
--   journal_numbers            up to 10, for looking them up
--   kind                       TEST_FIXTURE / opening or migration (OPENING*, MIGRATION*, IMPORT*, TALLY*) / manual
--                              journal / other — a classification for reading, never an instruction
--
-- ⚠️ NOTHING HERE SAYS A JOURNAL IS WRONG OR MAY BE DELETED. Posted journals are immutable; removing a TEST_FIXTURE
--    journal is a separate, explicitly approved operation (as GO-LIVE 02 was for org 180). A migration balance is
--    corrected by importing its open items, never by fabricating invoices to make the report tie.
--
-- Control accounts, as in mfin_p11c_ageing_posted_and_unapplied_VERIFY.sql: every customer receivable_account_id /
-- vendor payable_account_id of the organization, plus 1100 / 2000 of the book's legal-entity chart.

with books as (
  select ab.organization_id org, ab.id book, ab.book_code, ab.legal_entity_id le,
         mfin.fn_mfin_org_today(ab.organization_id) as_of
  from mfin.accounting_book ab
  where ab.status = 'ACTIVE'
),
ctrl as (
  select b.org, b.book, 'AR'::text side, a.id account_id
  from books b join mfin.chart_of_accounts ch on ch.legal_entity_id = b.le join mfin.account a on a.chart_of_accounts_id = ch.id
  where btrim(a.account_code) = '1100'
     or a.id in (select c.receivable_account_id from mfin.customer c where c.organization_id = b.org and c.receivable_account_id is not null)
  union
  select b.org, b.book, 'AP', a.id
  from books b join mfin.chart_of_accounts ch on ch.legal_entity_id = b.le join mfin.account a on a.chart_of_accounts_id = ch.id
  where btrim(a.account_code) = '2000'
     or a.id in (select v.payable_account_id from mfin.vendor v where v.organization_id = b.org and v.payable_account_id is not null)
),
lines as (
  select k.org, k.book, k.side, coalesce(nullif(je.source_document_type, ''), '(none)') src,
         je.id je_id, je.journal_number, je.journal_date,
         case when k.side = 'AR' then l.debit_amount - l.credit_amount else l.credit_amount - l.debit_amount end amt
  from ctrl k
  join books b on b.book = k.book
  join mfin.journal_entry_line l on l.account_id = k.account_id and l.status = 'ACTIVE'
  join mfin.journal_entry je on je.id = l.journal_entry_id and je.accounting_book_id = k.book
   and je.status = 'ACTIVE' and je.status_code = 'POSTED' and je.journal_date <= b.as_of
  where coalesce(je.source_document_type, '') not like k.side || '\_%'
)
select x.org, b.book_code, x.side, x.src as source_document_type,
       case when x.src like 'TEST\_FIXTURE%' then 'TEST_FIXTURE'
            when upper(x.src) ~ '^(OPENING|MIGRATION|IMPORT|TALLY)' then 'opening / migration'
            when upper(x.src) ~ 'MANUAL' then 'manual journal'
            else 'other' end                                                   as kind,
       count(distinct x.je_id)                                                 as journals,
       count(*)                                                                as lines,
       sum(x.amt)                                                              as net_on_control,
       min(x.journal_date)                                                     as first_date,
       max(x.journal_date)                                                     as last_date,
       (array_agg(distinct x.journal_number))[1:10]                            as journal_numbers
from lines x join books b on b.book = x.book
group by x.org, b.book_code, x.side, x.src
having sum(x.amt) <> 0
order by x.org, b.book_code, x.side, abs(sum(x.amt)) desc;

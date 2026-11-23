-- P11c / P12 VERIFY — READ-ONLY. Run in the Supabase SQL Editor any time (before or after the PROPOSED); it changes nothing.
--
-- For every organization and accounting book: the AR / AP ageing total as P11c computes it, side by side with the GL
-- balance of the customer / vendor control accounts, both as of the organization's today (mfin.fn_mfin_org_today).
--
--   ageing_total        = open POSTED invoices / bills (outstanding × rate) − unapplied POSTED receipts / payments
--   ageing_total_old    = what the ageing showed before P11c: every ACTIVE document with an outstanding amount, any
--                         status_code, and no unapplied cash
--   gl_control          = Σ(debit − credit) for AR, Σ(credit − debit) for AP, on the control accounts, POSTED journals
--   gl_non_document     = the part of gl_control posted by journals that are NOT an AR / AP document's own
--                         (source_document_type not AR_* / AP_*): opening balances, migrations, manual journals, fixtures
--   gl_test_fixture     = the part posted by TEST_FIXTURE* journals
--   non_document_by_source = gl_non_document split by source_document_type (P12-003 / P12-004: which journals they are)
--   draft_open          = open amount of ACTIVE documents NOT yet POSTED — what the old ageing counted and the ledger
--                         does not have (P12-002); draft_count = how many
--   difference          = gl_control − ageing_total
--
-- Control accounts: every receivable_account_id (AR) / payable_account_id (AP) of the organization's customers /
-- vendors, plus account 1100 (AR) / 2000 (AP) of the book's legal-entity chart.
--
-- Expected differences are LABELLED, never treated as errors (P12: classified from the journals themselves, not from
-- an organization number):
--   difference = gl_non_document, all of it TEST_FIXTURE     "expected: TEST_FIXTURE journals" (orgs 180 / 221 today)
--   difference = gl_non_document, none of it TEST_FIXTURE    "explained: control-account journals with no open documents
--                                                            behind them (migration / opening / manual)" — e.g. org 181's
--                                                            Tally import: AR 28,41,450 and AP 1,26,773 as plain journals;
--                                                            non_document_by_source names the source types
--   difference = gl_non_document, both kinds                 "expected: TEST_FIXTURE + migration / opening journals"
-- Anything else is shown as "UNEXPLAINED — investigate". A data limitation is not a report defect: the fix for a
-- migration difference is an open-items import, never invoices fabricated to make the totals tie.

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
gl as (
  select k.org, k.book, k.side,
         sum(case when k.side = 'AR' then l.debit_amount - l.credit_amount else l.credit_amount - l.debit_amount end) gl_control,
         sum(case when coalesce(je.source_document_type, '') not like k.side || '\_%'
                  then case when k.side = 'AR' then l.debit_amount - l.credit_amount else l.credit_amount - l.debit_amount end
                  else 0 end) gl_non_document,
         sum(case when coalesce(je.source_document_type, '') like 'TEST\_FIXTURE%'
                  then case when k.side = 'AR' then l.debit_amount - l.credit_amount else l.credit_amount - l.debit_amount end
                  else 0 end) gl_test_fixture
  from ctrl k
  join books b on b.book = k.book
  join mfin.journal_entry_line l on l.account_id = k.account_id and l.status = 'ACTIVE'
  join mfin.journal_entry je on je.id = l.journal_entry_id and je.accounting_book_id = k.book
   and je.status = 'ACTIVE' and je.status_code = 'POSTED' and je.journal_date <= b.as_of
  group by 1, 2, 3
),
nondoc as (
  select x.org, x.book, x.side, jsonb_object_agg(x.src, x.amt order by x.src) by_source
  from (
    select k.org, k.book, k.side, coalesce(nullif(je.source_document_type, ''), '(none)') src,
           sum(case when k.side = 'AR' then l.debit_amount - l.credit_amount else l.credit_amount - l.debit_amount end) amt
    from ctrl k
    join books b on b.book = k.book
    join mfin.journal_entry_line l on l.account_id = k.account_id and l.status = 'ACTIVE'
    join mfin.journal_entry je on je.id = l.journal_entry_id and je.accounting_book_id = k.book
     and je.status = 'ACTIVE' and je.status_code = 'POSTED' and je.journal_date <= b.as_of
    where coalesce(je.source_document_type, '') not like k.side || '\_%'
    group by 1, 2, 3, 4
    having sum(case when k.side = 'AR' then l.debit_amount - l.credit_amount else l.credit_amount - l.debit_amount end) <> 0) x
  group by 1, 2, 3
),
docs as (
  select b.org, b.book, 'AR'::text side,
         coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)) filter (where i.status_code = 'POSTED'), 0) open_posted,
         coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 0) open_any_status,
         count(i.id) filter (where i.status_code is distinct from 'POSTED') draft_count
  from books b left join mfin.ar_invoice i on i.accounting_book_id = b.book and i.organization_id = b.org and i.status = 'ACTIVE'
   and i.outstanding_txn_amount > 0 and i.posting_date <= b.as_of
  group by 1, 2
  union all
  select b.org, b.book, 'AP',
         coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)) filter (where i.status_code = 'POSTED'), 0),
         coalesce(sum(i.outstanding_txn_amount * coalesce(i.exchange_rate, 1)), 0),
         count(i.id) filter (where i.status_code is distinct from 'POSTED')
  from books b left join mfin.ap_invoice i on i.accounting_book_id = b.book and i.organization_id = b.org and i.status = 'ACTIVE'
   and i.outstanding_txn_amount > 0 and i.posting_date <= b.as_of
  group by 1, 2
),
cash as (
  select b.org, b.book, 'AR'::text side,
         coalesce(sum((rc.transaction_amount - coalesce(al.applied, 0)) * coalesce(rc.exchange_rate, 1)), 0) unapplied
  from books b
  left join mfin.receipt rc on rc.accounting_book_id = b.book and rc.organization_id = b.org and rc.status = 'ACTIVE'
   and rc.status_code = 'POSTED' and rc.receipt_date <= b.as_of
  left join lateral (select sum(a.allocated_txn_amount) applied from mfin.receipt_allocation a where a.receipt_id = rc.id and a.status = 'ACTIVE') al on true
  where rc.id is null or rc.transaction_amount > coalesce(al.applied, 0)
  group by 1, 2
  union all
  select b.org, b.book, 'AP',
         coalesce(sum((py.transaction_amount - coalesce(al.applied, 0)) * coalesce(py.exchange_rate, 1)), 0)
  from books b
  left join mfin.payment py on py.accounting_book_id = b.book and py.organization_id = b.org and py.status = 'ACTIVE'
   and py.status_code = 'POSTED' and py.payment_date <= b.as_of
  left join lateral (select sum(a.allocated_txn_amount) applied from mfin.payment_allocation a where a.payment_id = py.id and a.status = 'ACTIVE') al on true
  where py.id is null or py.transaction_amount > coalesce(al.applied, 0)
  group by 1, 2
)
select b.org, b.book_code, d.side, b.as_of,
       d.open_posted - coalesce(c.unapplied, 0)                    as ageing_total,
       d.open_any_status                                          as ageing_total_old,
       d.open_any_status - d.open_posted                          as draft_open,
       d.draft_count,
       coalesce(c.unapplied, 0)                                   as unapplied_cash,
       coalesce(g.gl_control, 0)                                  as gl_control,
       coalesce(g.gl_control, 0) - (d.open_posted - coalesce(c.unapplied, 0)) as difference,
       coalesce(g.gl_non_document, 0)                             as gl_non_document,
       coalesce(g.gl_test_fixture, 0)                             as gl_test_fixture,
       nd.by_source                                               as non_document_by_source,
       case
         when coalesce(g.gl_control, 0) = d.open_posted - coalesce(c.unapplied, 0) then 'ties'
         when coalesce(g.gl_control, 0) - (d.open_posted - coalesce(c.unapplied, 0)) <> coalesce(g.gl_non_document, 0)
           then 'UNEXPLAINED — investigate'
         when coalesce(g.gl_test_fixture, 0) = coalesce(g.gl_non_document, 0)
           then 'expected: TEST_FIXTURE journals on the control account'
         when coalesce(g.gl_test_fixture, 0) = 0
           then 'explained: control-account journals with no open documents behind them (migration / opening / manual) — see non_document_by_source'
         else 'expected: TEST_FIXTURE + migration / opening journals on the control account'
       end                                                        as status
from books b
join docs d on d.org = b.org and d.book = b.book
left join cash c on c.org = b.org and c.book = b.book and c.side = d.side
left join gl g on g.org = b.org and g.book = b.book and g.side = d.side
left join nondoc nd on nd.org = b.org and nd.book = b.book and nd.side = d.side
order by b.org, b.book_code, d.side;

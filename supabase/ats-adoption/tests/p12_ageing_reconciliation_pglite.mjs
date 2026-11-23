/* global process, console, URL */
// P12 — PGlite run of the two READ-ONLY diagnostics, on a model of every case P12 names:
//   supabase/ats-adoption/mfin_p11c_ageing_posted_and_unapplied_VERIFY.sql  (ageing vs control-account GL, labelled)
//   supabase/ats-adoption/mfin_p12_control_account_journals_QUERY.sql        (which non-document journals they are)
// The model posts exactly as mfin.fn_mfin_post_document does (20260930231000): an invoice Dr AR / a bill Cr AP for its
// total; a receipt Dr bank / Cr AR and a payment Dr AP / Cr bank for their FULL amount; an allocation posts nothing
// (it only lowers the document's outstanding); an AR credit note Cr AR (fn_mfin_post_credit_note, 20260930233000).
// Only PGlite is needed:  HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/p12_ageing_reconciliation_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const db = new PGlite()
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

await db.exec(`
create schema mfin;
create function mfin.fn_mfin_org_today(bigint) returns date language sql as $$ select date '2026-03-31' $$;
create table mfin.accounting_book (id text primary key, organization_id bigint, book_code text, legal_entity_id text, status text);
create table mfin.chart_of_accounts (id text primary key, legal_entity_id text);
create table mfin.account (id text primary key, chart_of_accounts_id text, account_code text);
create table mfin.customer (id text primary key, organization_id bigint, receivable_account_id text);
create table mfin.vendor (id text primary key, organization_id bigint, payable_account_id text);
create table mfin.journal_entry (id text primary key, accounting_book_id text, journal_number text, source_document_type text, status text, status_code text, journal_date date);
create table mfin.journal_entry_line (id serial primary key, journal_entry_id text, account_id text, debit_amount numeric, credit_amount numeric, status text);
create table mfin.ar_invoice (id text primary key, organization_id bigint, accounting_book_id text, outstanding_txn_amount numeric, exchange_rate numeric, status text, status_code text, posting_date date);
create table mfin.ap_invoice (like mfin.ar_invoice);
create table mfin.receipt (id text primary key, organization_id bigint, accounting_book_id text, transaction_amount numeric, exchange_rate numeric, receipt_date date, status text, status_code text);
create table mfin.payment (id text primary key, organization_id bigint, accounting_book_id text, transaction_amount numeric, exchange_rate numeric, payment_date date, status text, status_code text);
create table mfin.receipt_allocation (receipt_id text, allocated_txn_amount numeric, status text);
create table mfin.payment_allocation (payment_id text, allocated_txn_amount numeric, status text);
create function je(p_id text, p_book text, p_src text, p_acct text, p_dr numeric, p_cr numeric) returns void language sql as $$
  insert into mfin.journal_entry values (p_id, p_book, 'JE-' || p_id, p_src, 'ACTIVE', 'POSTED', '2026-03-01') on conflict do nothing;
  insert into mfin.journal_entry_line (journal_entry_id, account_id, debit_amount, credit_amount, status) values (p_id, p_acct, p_dr, p_cr, 'ACTIVE');
$$;
-- Books: 221 has TWO (ZAP1 on LE1, BT001 on LE2); 181, 180, 998 one each. Every chart has 1100 and 2000.
insert into mfin.accounting_book values ('b221', 221, 'ZAP1', 'le1', 'ACTIVE'), ('b221x', 221, 'BT001', 'le2', 'ACTIVE'),
  ('b181', 181, 'TLY1', 'le3', 'ACTIVE'), ('b180', 180, 'AMZ1', 'le4', 'ACTIVE'), ('b998', 998, 'GAP1', 'le5', 'ACTIVE');
insert into mfin.chart_of_accounts values ('ch1', 'le1'), ('ch2', 'le2'), ('ch3', 'le3'), ('ch4', 'le4'), ('ch5', 'le5');
insert into mfin.account values ('ar1', 'ch1', '1100'), ('ap1', 'ch1', '2000'), ('ar2', 'ch2', '1100'), ('ap2', 'ch2', '2000'),
  ('ar3', 'ch3', '1100'), ('ap3', 'ch3', '2000'), ('ar4', 'ch4', '1100'), ('ap4', 'ch4', '2000'), ('ar5', 'ch5', '1100'), ('ap5', 'ch5', '2000');

-- 221 / ZAP1 — posted invoice 5,000 credited 1,000 (outstanding 4,000 - 1,500 applied = 2,500);
--   receipt 2,000 with 1,500 applied (500 unapplied); receipt 300 fully unapplied; a DRAFT 777 (no journal).
insert into mfin.ar_invoice values ('i1', 221, 'b221', 2500, 1, 'ACTIVE', 'POSTED', '2026-03-01'), ('i2', 221, 'b221', 777, 1, 'ACTIVE', 'DRAFT', '2026-03-02');
select je('j1', 'b221', 'AR_INVOICE', 'ar1', 5000, 0);
select je('j2', 'b221', 'AR_CREDIT_NOTE', 'ar1', 0, 1000);
insert into mfin.receipt values ('r1', 221, 'b221', 2000, 1, '2026-03-05', 'ACTIVE', 'POSTED'), ('r2', 221, 'b221', 300, 1, '2026-03-06', 'ACTIVE', 'POSTED');
insert into mfin.receipt_allocation values ('r1', 1500, 'ACTIVE'), ('r1', 400, 'REVERSED');
select je('j3', 'b221', 'AR_RECEIPT', 'ar1', 0, 2000);
select je('j4', 'b221', 'AR_RECEIPT', 'ar1', 0, 300);
-- 221 / ZAP1 AP — bill 7,000, payment 3,000 applied in full (AP 4,000).
insert into mfin.ap_invoice values ('v1', 221, 'b221', 4000, 1, 'ACTIVE', 'POSTED', '2026-03-03');
insert into mfin.payment values ('p1', 221, 'b221', 3000, 1, '2026-03-09', 'ACTIVE', 'POSTED');
insert into mfin.payment_allocation values ('p1', 3000, 'ACTIVE');
select je('j5', 'b221', 'AP_INVOICE', 'ap1', 0, 7000);
select je('j6', 'b221', 'AP_PAYMENT', 'ap1', 3000, 0);
-- 221 / BT001 — its own posted invoice 1,000. Must not leak into ZAP1, nor ZAP1 into it.
insert into mfin.ar_invoice values ('i3', 221, 'b221x', 1000, 1, 'ACTIVE', 'POSTED', '2026-03-04');
select je('j7', 'b221x', 'AR_INVOICE', 'ar2', 1000, 0);
-- 181 — Tally migration: AR 28,41,450 and AP 1,26,773 as plain journals, no open documents.
select je('j8', 'b181', 'TALLY_IMPORT', 'ar3', 2841450, 0);
select je('j9', 'b181', 'TALLY_IMPORT', 'ap3', 0, 126773);
-- 180 — a TEST_FIXTURE journal on AR, nothing else.
select je('j10', 'b180', 'TEST_FIXTURE', 'ar4', 25000, 0);
-- 998 — a POSTED invoice whose journal is missing: a genuine defect, must not be labelled away.
insert into mfin.ar_invoice values ('i4', 998, 'b998', 900, 1, 'ACTIVE', 'POSTED', '2026-03-01');
`)

const rows = (await db.query(fs.readFileSync(A + 'mfin_p11c_ageing_posted_and_unapplied_VERIFY.sql', 'utf8'))).rows
const get = (org, book, side) => rows.find((r) => r.org === org && r.book_code === book && r.side === side)
const n = (v) => (v === null || v === undefined ? null : Number(v))
const pick = (r) => ({ ageing: n(r.ageing_total), old: n(r.ageing_total_old), draft: n(r.draft_open), drafts: n(r.draft_count),
                       unapplied: n(r.unapplied_cash), gl: n(r.gl_control), diff: n(r.difference), status: r.status })

expect('221 ZAP1 AR: credit note, partial + unapplied receipts and a DRAFT — ties; the draft is shown, not counted',
  pick(get(221, 'ZAP1', 'AR')), { ageing: 1700, old: 3277, draft: 777, drafts: 1, unapplied: 800, gl: 1700, diff: 0, status: 'ties' })
expect('221 ZAP1 AP: bill, payment applied in full — ties',
  pick(get(221, 'ZAP1', 'AP')), { ageing: 4000, old: 4000, draft: 0, drafts: 0, unapplied: 0, gl: 4000, diff: 0, status: 'ties' })
expect('221 BT001 AR: the second book is reported on its own and ties',
  pick(get(221, 'BT001', 'AR')), { ageing: 1000, old: 1000, draft: 0, drafts: 0, unapplied: 0, gl: 1000, diff: 0, status: 'ties' })
expect('181 AR: migrated balance with no open documents — explained, not a defect',
  [n(get(181, 'TLY1', 'AR').ageing_total), n(get(181, 'TLY1', 'AR').gl_control), get(181, 'TLY1', 'AR').status.startsWith('explained: control-account journals with no open documents'),
   get(181, 'TLY1', 'AR').non_document_by_source], [0, 2841450, true, { TALLY_IMPORT: 2841450 }])
expect('181 AP: the same for AP', [n(get(181, 'TLY1', 'AP').gl_control), get(181, 'TLY1', 'AP').status.startsWith('explained:')], [126773, true])
expect('180 AR: TEST_FIXTURE journal — expected, named', [n(get(180, 'AMZ1', 'AR').gl_test_fixture), get(180, 'AMZ1', 'AR').status],
  [25000, 'expected: TEST_FIXTURE journals on the control account'])
expect('998 AR: a POSTED invoice without its journal stays UNEXPLAINED', [n(get(998, 'GAP1', 'AR').difference), get(998, 'GAP1', 'AR').status],
  [-900, 'UNEXPLAINED — investigate'])

const trace = (await db.query(fs.readFileSync(A + 'mfin_p12_control_account_journals_QUERY.sql', 'utf8'))).rows
  .map((r) => [r.org, r.book_code, r.side, r.source_document_type, r.kind, Number(r.journals), Number(r.net_on_control)])
expect('trace: only non-document journals, classified, per org / book / side', trace, [
  [180, 'AMZ1', 'AR', 'TEST_FIXTURE', 'TEST_FIXTURE', 1, 25000],
  [181, 'TLY1', 'AP', 'TALLY_IMPORT', 'opening / migration', 1, 126773],
  [181, 'TLY1', 'AR', 'TALLY_IMPORT', 'opening / migration', 1, 2841450],
])
console.log(failed ? `${failed} FAILED` : 'ALL PASSED'); process.exit(failed ? 1 : 0)

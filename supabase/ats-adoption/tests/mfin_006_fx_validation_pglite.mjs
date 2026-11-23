/* global process, console, URL */
// MFIN-006 — FX amount and reporting validation.
//
// Runs the REAL bodies (extracted verbatim from the migrations named below, never retyped)
// of the functions that create and settle money documents and the functions that report on
// them, against a PGlite database seeded with TWO accounting books in ONE organization —
// BOOK_INR (functional currency INR) and BOOK_USD (functional currency USD), each under its
// own legal entity — the exact shape of Part 2's scenario list in
// docs/mfin-playbook/backlog/2026-10-25_decision_register.txt Prompt 07.
//
// Identity/authority/tenant-FK helpers (auth.uid, fn_caller_organization_id,
// fn_mfin_has_privilege, fn_mfin_assert_tenant_fk, fn_mfin_assert_entity_alignment,
// fn_mfin_assert_payload_keys, fn_mfin_settlement_amount, fn_mfin_issue_document_number,
// fn_mfin_recompute_ar_invoice_settlement) are STUBBED to permissive/minimal versions —
// MFIN-006 is about currency correctness, not RBAC or document numbering, and those paths
// are exercised by other tests already in this readiness script. Every currency-bearing
// branch under test — the book resolution, the foreign-currency refusal on invoice and
// receipt creation, the currency/book mismatch refusal on receipt allocation, and every
// reporting function — is the UNMODIFIED body from the migration cited beside it.
//
// PART A proves the current, as-shipped behaviour (Part 1/Part 2 of the MFIN-006 report):
//   - an INR invoice in the INR book, settled by an INR receipt — happy path;
//   - a USD invoice in the USD book — happy path;
//   - a USD invoice attempted in the INR book — refused (exact message asserted);
//   - a USD receipt (created in the USD book) applied to the INR invoice — refused, by the
//     accounting-book mismatch guard, BEFORE the currency-mismatch guard is ever reached
//     (recorded exactly, since the task calls for recording exactly what happens, not what
//     was expected to happen);
//   - mfin.fn_mfin_run_report('ar-aging', ...) scoped per book — proves the existing,
//     correct pattern: no mixing between books;
//   - mfin.fn_mfin_collections_summary / fn_mfin_list_collections / fn_mfin_list_expenses —
//     proves the DEFECT fixed in mfin_006_01_collections_expenses_book_scope_PROPOSED.sql:
//     with invoices/bills outstanding in both books, the CURRENT (unpatched) bodies sum the
//     USD and INR amounts together into one number and label it with whichever book
//     fn_mfin_resolve_book(org, null) happens to default to.
//
// mfin_006_01_collections_expenses_book_scope_PROPOSED.sql was reviewed and rebuilt to apply
// strictly AFTER mfin_p12_collections_posted_and_unapplied_PROPOSED.sql (both redefine
// fn_mfin_list_collections/fn_mfin_collections_summary starting from the same pre-P12 body,
// so whichever applies first would permanently block the other; P12 is the planned order).
// PART B now applies the two files in that order (both the LF and CRLF variant of every
// body, since production stores the 2026-09-30 batch with CRLF — C16_DRIFT.md #8) and proves:
// the cross-book sum/mislabel defect is fixed, P12's own behaviour (POSTED-only invoices,
// unapplied-receipts reporting) is preserved and is now ALSO correctly book-scoped, applying
// the fix before P12 is refused by name, and the rollback restores P12's after-bodies exactly
// (not the pre-P12 ones) on both line-ending variants.
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/mfin_006_fx_validation_pglite.mjs

import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'

const uuidNative = fs.readFileSync(ROOT + 'supabase/migrations/20261007210000_uuid_native_mfin.sql', 'utf8')
const reportingMig = fs.readFileSync(ROOT + 'supabase/migrations/20260930232000_mfin_reporting_and_dashboard.sql', 'utf8')
const lifecycleMig = fs.readFileSync(ROOT + 'supabase/migrations/20260930233000_mfin_document_lifecycle.sql', 'utf8')
const P12_SQL = fs.readFileSync(A + 'mfin_p12_collections_posted_and_unapplied_PROPOSED.sql', 'utf8')
const FIX_SQL = fs.readFileSync(A + 'mfin_006_01_collections_expenses_book_scope_PROPOSED.sql', 'utf8')
const ROLLBACK_SQL = fs.readFileSync(A + 'rollbacks/mfin_006_01_collections_expenses_book_scope_PROPOSED_rollback.sql', 'utf8')

// Extracts one `CREATE OR REPLACE FUNCTION ... $function$;` statement verbatim (uuid-native
// migration style — uppercase keywords, dollar-quoted as $function$).
const wholeUpper = (src, name) => {
  const start = src.indexOf(`CREATE OR REPLACE FUNCTION mfin.${name}(`)
  if (start < 0) throw new Error(`not found: ${name}`)
  const end = src.indexOf('$function$;', start)
  if (end < 0) throw new Error(`end not found for: ${name}`)
  return src.slice(start, end + '$function$;'.length)
}
// Extracts one `create or replace function ... end $$;`/`$$;` statement verbatim (lowercase
// migration style, same extractor shape as p12_collections_pglite.mjs and
// record_live_functions_pglite.mjs in this directory).
const wholeLower = (src, name) => {
  const i = src.indexOf(`create or replace function mfin.${name}(`)
  if (i < 0) throw new Error(`not found: ${name}`)
  const ends = [src.indexOf('end $$;', i) + 7, src.indexOf('\n$$;', i) + 4].filter((k) => k > i + 10)
  return src.slice(i, Math.min(...ends))
}
// Extracts one `create or replace function ... language sql ... $$ ... $$` one-liner.
const wholeSqlOneLiner = (src, name) => {
  const i = src.indexOf(`create or replace function mfin.${name}(`)
  if (i < 0) throw new Error(`not found: ${name}`)
  const end = src.indexOf('$$;', src.indexOf('$$', i) + 2)
  return src.slice(i, end + 3)
}

const CREATE_AR_INVOICE = wholeUpper(uuidNative, 'fn_mfin_create_ar_invoice_core')
const CREATE_RECEIPT = wholeUpper(uuidNative, 'fn_mfin_create_receipt_core')
const ALLOCATE_RECEIPT = wholeUpper(uuidNative, 'fn_mfin_allocate_receipt')
const RESOLVE_BOOK = wholeLower(reportingMig, 'fn_mfin_resolve_book')
const QUERY_DATE = wholeLower(reportingMig, 'fn_mfin_query_date')
const AGING_BUCKET = wholeSqlOneLiner(reportingMig, 'fn_mfin_aging_bucket')
const RUN_REPORT = wholeLower(reportingMig, 'fn_mfin_run_report')
const LIST_COLLECTIONS_BEFORE = wholeLower(reportingMig, 'fn_mfin_list_collections')
const COLLECTIONS_SUMMARY_BEFORE = wholeLower(reportingMig, 'fn_mfin_collections_summary')
const LIST_EXPENSES_BEFORE = wholeLower(lifecycleMig, 'fn_mfin_list_expenses')
const toCRLF = (s) => s.replace(/\n/g, '\r\n')

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}
const expectThrows = async (label, fn, wantMessageIncludes) => {
  try {
    await fn()
    failed++
    console.log('✘', label, 'did not throw')
  } catch (e) {
    const ok = e.message.includes(wantMessageIncludes)
    if (!ok) failed++
    console.log(ok ? '✔' : '✘', label, ok ? '' : `threw "${e.message}", expected to include "${wantMessageIncludes}"`)
  }
}

const ACTOR = '00000000-0000-0000-0000-00000000a001'
const ORG = 221
const LE_INR = '10000000-0000-0000-0000-000000000001'
const LE_USD = '10000000-0000-0000-0000-000000000002'
const BOOK_INR = '20000000-0000-0000-0000-000000000001'
const BOOK_USD = '20000000-0000-0000-0000-000000000002'
const FY = '30000000-0000-0000-0000-000000000001'
const AP_INR = '40000000-0000-0000-0000-000000000001'
const AP_USD = '40000000-0000-0000-0000-000000000002'
const CUSTOMER = '50000000-0000-0000-0000-000000000001'
const BANK_INR = '60000000-0000-0000-0000-000000000001'
const BANK_USD = '60000000-0000-0000-0000-000000000002'

const setupDb = async () => {
  const db = new PGlite()
  await db.exec(`
create schema mfin; create schema admin; create schema auth;
create role authenticated; create role anon; create role service_role;

-- ── Identity / authority / tenant-FK stubs. Not under test; see file header. ─────────────
create function auth.uid() returns uuid language sql as 'select ''${ACTOR}''::uuid';
create function admin.fn_session_account_usable() returns boolean language sql as 'select true';
create function admin.fn_caller_organization_id() returns bigint language sql as 'select ${ORG}::bigint';
create function mfin.fn_mfin_read_org(text) returns bigint language sql as 'select ${ORG}::bigint';
create function mfin.fn_mfin_has_privilege(bigint, text[], text) returns boolean language sql as 'select true';
create function mfin.fn_mfin_assert_payload_keys(jsonb, text[], text) returns void language plpgsql as 'begin end';
create function mfin.fn_mfin_assert_tenant_fk(bigint, text, uuid) returns void language plpgsql as 'begin end';
create function mfin.fn_mfin_assert_entity_alignment(uuid, text, uuid) returns void language plpgsql as 'begin end';
create function mfin.fn_mfin_settlement_amount(text, text) returns numeric language plpgsql as $$
begin
  if nullif($1,'') is null then raise exception '% is required.', $2; end if;
  return $1::numeric;
end $$;
create sequence mfin.test_doc_seq;
create function mfin.fn_mfin_issue_document_number(bigint, uuid, text, uuid) returns text language sql as
  $$ select $3 || '-' || nextval('mfin.test_doc_seq')::text $$;
-- Minimal real effect (not the real body): recomputes paid/outstanding from allocations.
-- Not under test — the currency-equality guard it runs after is what this file verifies.
create function mfin.fn_mfin_recompute_ar_invoice_settlement(uuid) returns void language plpgsql as $$
declare v_paid numeric;
begin
  select coalesce(sum(allocated_txn_amount), 0) into v_paid from mfin.receipt_allocation
  where ar_invoice_id = $1 and status = 'ACTIVE';
  update mfin.ar_invoice set paid_txn_amount = v_paid, outstanding_txn_amount = total_txn_amount - v_paid where id = $1;
end $$;

-- ── Schema the real bodies under test actually touch. ────────────────────────────────────
create table mfin.legal_entity (id uuid primary key, organization_id bigint, legal_entity_code text);
create table mfin.accounting_book (id uuid primary key, organization_id bigint, legal_entity_id uuid,
  book_code text, book_name text, functional_currency_code text, status text default 'ACTIVE',
  fiscal_calendar_id uuid, created_at timestamptz default now());
create table mfin.fiscal_year (id uuid primary key, fiscal_calendar_id uuid, start_date date, end_date date);
create table mfin.accounting_period (id uuid primary key, fiscal_year_id uuid);
create table mfin.customer (id uuid primary key, organization_id bigint, customer_name text);
create table mfin.ar_invoice (id uuid primary key default gen_random_uuid(),
  organization_id bigint, legal_entity_id uuid, customer_id uuid, accounting_book_id uuid, accounting_period_id uuid,
  payment_term_id uuid, invoice_number text, invoice_date date, due_date date,
  transaction_currency_code text, functional_currency_code text,
  exchange_rate numeric, exchange_rate_date date, exchange_rate_source text,
  subtotal_txn_amount numeric, tax_txn_amount numeric, total_txn_amount numeric, total_func_amount numeric,
  paid_txn_amount numeric, outstanding_txn_amount numeric,
  status_code text, status text, posted_journal_entry_id uuid,
  created_at timestamptz, created_by uuid, updated_at timestamptz, updated_by uuid);
create table mfin.ar_invoice_line (id uuid primary key default gen_random_uuid(), ar_invoice_id uuid, line_number int,
  description text, quantity numeric, unit_price numeric, line_amount numeric, tax_amount numeric,
  project_id uuid, revenue_account_id uuid, tax_category_id uuid, tax_rate_id uuid, status text,
  created_at timestamptz, created_by uuid, updated_at timestamptz, updated_by uuid);
create table mfin.receipt (id uuid primary key default gen_random_uuid(),
  organization_id bigint, legal_entity_id uuid, customer_id uuid, accounting_book_id uuid, accounting_period_id uuid,
  receipt_number text, receipt_date date, reference_number text,
  transaction_currency_code text, functional_currency_code text,
  exchange_rate numeric, exchange_rate_date date, exchange_rate_source text,
  transaction_amount numeric, functional_amount numeric,
  payment_method_code text, bank_or_cash_account_id uuid,
  status_code text, status text, posted_journal_entry_id uuid,
  created_at timestamptz, created_by uuid, updated_at timestamptz, updated_by uuid);
create table mfin.receipt_allocation (id uuid primary key default gen_random_uuid(),
  receipt_id uuid, ar_invoice_id uuid, allocated_txn_amount numeric, allocated_func_amount numeric,
  allocation_date date, status text, created_at timestamptz, created_by uuid, updated_at timestamptz, updated_by uuid);
create table mfin.ap_invoice (id uuid primary key default gen_random_uuid(),
  organization_id bigint, accounting_book_id uuid, status text, status_code text, invoice_date date, due_date date,
  internal_document_number text, vendor_invoice_number text, vendor_id uuid,
  outstanding_txn_amount numeric, total_txn_amount numeric, exchange_rate numeric default 1);
create table mfin.ap_invoice_line (id uuid primary key default gen_random_uuid(), ap_invoice_id uuid, status text,
  description text, line_amount numeric, tax_amount numeric, expense_or_asset_account_id uuid, line_number int);
create table mfin.account (id uuid primary key default gen_random_uuid(), account_type_code text, account_code text, account_name text);
create table mfin.vendor (id uuid primary key default gen_random_uuid(), vendor_name text);
create table mfin.project (id uuid primary key default gen_random_uuid(), project_code text, project_name text);

-- fn_mfin_run_report's trial-balance/balance-sheet/income-statement/project-margin branches
-- call fn_mfin_gl_lines, which this test never exercises (only 'ar-aging' is called), but
-- the function still has to exist and typecheck for fn_mfin_run_report itself to CREATE.
create function mfin.fn_mfin_gl_lines(uuid, date, date) returns table(
  line_id uuid, account_id uuid, account_code text, account_name text, account_class text,
  project_id uuid, journal_date date, journal_number text, description text,
  debit numeric, credit numeric, line_number int) language sql as $$ select
  null::uuid, null::uuid, null::text, null::text, null::text, null::uuid, null::date, null::text, null::text,
  null::numeric, null::numeric, null::int where false $$;

${RESOLVE_BOOK}
${QUERY_DATE}
${AGING_BUCKET}
${RUN_REPORT}
${CREATE_AR_INVOICE}
${CREATE_RECEIPT}
${ALLOCATE_RECEIPT}

-- ── Fixtures: one org, two legal entities, one INR book and one USD book. ────────────────
insert into mfin.legal_entity values ('${LE_INR}', ${ORG}, 'LE-INR');
insert into mfin.legal_entity values ('${LE_USD}', ${ORG}, 'LE-USD');
insert into mfin.fiscal_year values ('${FY}', null, '2026-01-01', '2026-12-31');
insert into mfin.accounting_book (id, organization_id, legal_entity_id, book_code, book_name, functional_currency_code, created_at)
  values ('${BOOK_INR}', ${ORG}, '${LE_INR}', 'INR-BOOK', 'India Book', 'INR', now() - interval '2 days'),
         ('${BOOK_USD}', ${ORG}, '${LE_USD}', 'USD-BOOK', 'US Book', 'USD', now() - interval '1 day');
insert into mfin.accounting_period values ('${AP_INR}', '${FY}'), ('${AP_USD}', '${FY}');
insert into mfin.customer values ('${CUSTOMER}', ${ORG}, 'Acme Global');
`)
  return db
}

const q = async (db, sql) => (await db.query(sql)).rows
const createArInvoice = async (db, { book, le, period, ccy, invDate, dueDate, qty, price }) => {
  const header = { legalEntityId: le, customerId: CUSTOMER, accountingBookId: book, accountingPeriodId: period,
    paymentTermId: null, invoiceDate: invDate, dueDate, transactionCurrencyCode: ccy }
  const lines = [{ description: 'Services', quantity: qty, unitPrice: price, taxAmount: 0, projectId: null, revenueAccountId: null }]
  const r = await q(db, `select mfin.fn_mfin_create_ar_invoice_core('${JSON.stringify(header).replace(/'/g, "''")}'::jsonb, '${JSON.stringify(lines).replace(/'/g, "''")}'::jsonb) id`)
  return r[0].id
}
const createReceipt = async (db, { book, le, period, ccy, acct, amount, date }) => {
  const payload = { legalEntityId: le, customerId: CUSTOMER, accountingBookId: book, accountingPeriodId: period,
    receiptDate: date, transactionCurrencyCode: ccy, transactionAmount: String(amount),
    paymentMethodCode: 'WIRE', bankOrCashAccountId: acct, referenceNumber: 'REF-1' }
  const r = await q(db, `select mfin.fn_mfin_create_receipt_core('${JSON.stringify(payload).replace(/'/g, "''")}'::jsonb) id`)
  return r[0].id
}
const allocateReceipt = async (db, { receiptId, invoiceId, amount, date }) => {
  const payload = { receiptId, arInvoiceId: invoiceId, allocationAmount: String(amount), allocationDate: date }
  return q(db, `select mfin.fn_mfin_allocate_receipt('${JSON.stringify(payload).replace(/'/g, "''")}'::jsonb) r`)
}

// ════════════════════════════════════════════════════════════════════════════════════════
// PART A — current (unpatched) behaviour.
// ════════════════════════════════════════════════════════════════════════════════════════
{
  const db = await setupDb()

  // Happy path: an INR invoice, settled by an INR receipt, in the INR book.
  const inrInvoiceId = await createArInvoice(db, {
    book: BOOK_INR, le: LE_INR, period: AP_INR, ccy: 'INR', invDate: '2026-10-01', dueDate: '2026-10-15', qty: 1, price: 1000,
  })
  let row = (await q(db, `select transaction_currency_code, functional_currency_code, exchange_rate, total_txn_amount, outstanding_txn_amount from mfin.ar_invoice where id = '${inrInvoiceId}'`))[0]
  expect('INR invoice: same-currency, rate 1, fully outstanding', row,
    { transaction_currency_code: 'INR', functional_currency_code: 'INR', exchange_rate: '1', total_txn_amount: '1000', outstanding_txn_amount: '1000' })

  const inrReceiptId = await createReceipt(db, { book: BOOK_INR, le: LE_INR, period: AP_INR, ccy: 'INR', acct: BANK_INR, amount: 1000, date: '2026-10-05' })
  await allocateReceipt(db, { receiptId: inrReceiptId, invoiceId: inrInvoiceId, amount: 1000, date: '2026-10-05' })
  row = (await q(db, `select paid_txn_amount, outstanding_txn_amount from mfin.ar_invoice where id = '${inrInvoiceId}'`))[0]
  expect('INR receipt fully settles the INR invoice', row, { paid_txn_amount: '1000', outstanding_txn_amount: '0' })

  // Happy path: a USD invoice in the USD book.
  const usdInvoiceId = await createArInvoice(db, {
    book: BOOK_USD, le: LE_USD, period: AP_USD, ccy: 'USD', invDate: '2026-10-01', dueDate: '2026-10-15', qty: 1, price: 500,
  })
  row = (await q(db, `select transaction_currency_code, functional_currency_code, outstanding_txn_amount from mfin.ar_invoice where id = '${usdInvoiceId}'`))[0]
  expect('USD invoice in the USD book: same-currency, unconverted', row,
    { transaction_currency_code: 'USD', functional_currency_code: 'USD', outstanding_txn_amount: '500' })

  // A USD invoice attempted in the INR book — refused, not converted or mixed.
  await expectThrows('USD invoice attempted in the INR book is refused',
    () => createArInvoice(db, { book: BOOK_INR, le: LE_INR, period: AP_INR, ccy: 'USD', invDate: '2026-10-01', dueDate: '2026-10-15', qty: 1, price: 100 }),
    'Foreign-currency invoices are not supported yet. This book reports in INR')

  // A USD receipt (necessarily created in the USD book, since create_receipt_core pins the
  // receipt's currency to its own book, which here is tied to the USD legal entity) applied
  // to the INR invoice. Record EXACTLY what happens: under this schema a different book
  // always also means a different legal entity, and fn_mfin_allocate_receipt checks legal
  // entity BEFORE accounting book BEFORE currency — so the refusal a USD-vs-INR attempt
  // actually gets is the legal-entity guard, never reaching the currency-mismatch message
  // at all. The underlying outcome is identical (refused, not converted or mixed); only the
  // wording of the first guard to fire differs from a naive reading of the currency check.
  const usdReceiptId = await createReceipt(db, { book: BOOK_USD, le: LE_USD, period: AP_USD, ccy: 'USD', acct: BANK_USD, amount: 100, date: '2026-10-05' })
  await expectThrows('USD receipt applied to the INR invoice is refused (legal-entity guard, reached before the accounting-book and currency checks)',
    () => allocateReceipt(db, { receiptId: usdReceiptId, invoiceId: inrInvoiceId, amount: 100, date: '2026-10-05' }),
    'A receipt may only settle an invoice of the same legal entity.')

  // Per-book reports never mix currencies: ar-aging scoped to each book in turn.
  // The INR invoice was already fully settled above (outstanding 0), so ar-aging correctly
  // shows zero open INR rows here — this assertion is about the CURRENCY label and the
  // absence of the USD invoice, not about an open balance.
  let rep = (await q(db, `select mfin.fn_mfin_run_report('ar-aging', '{"bookCode":"INR-BOOK"}'::jsonb) r`))[0].r
  expect('ar-aging for the INR book: labelled INR, no USD rows (INR invoice already settled)', { currency: rep.currency, rowCount: rep.rows.length - 1 }, { currency: 'INR', rowCount: 0 })
  rep = (await q(db, `select mfin.fn_mfin_run_report('ar-aging', '{"bookCode":"USD-BOOK"}'::jsonb) r`))[0].r
  // (the USD invoice here is fully outstanding; count rows minus the Total row)
  expect('ar-aging for the USD book: USD only, no INR rows', { currency: rep.currency, rowCount: rep.rows.length - 1 }, { currency: 'USD', rowCount: 1 })

  // Add outstanding AP bills in each book for the expenses defect (AP bill creation shares
  // the exact same currency guard as AR invoice creation, already proven above; these rows
  // exist to drive the collections/expenses reports, which is this part's subject).
  await q(db, `insert into mfin.vendor (id, vendor_name) values ('${'70000000-0000-0000-0000-000000000001'}', 'Acme Vendor')`)
  await q(db, `insert into mfin.account (id, account_type_code, account_code, account_name) values ('${'80000000-0000-0000-0000-000000000001'}', 'EXPENSE', '6000', 'Consulting')`)
  await db.exec(`
    insert into mfin.ap_invoice (id, organization_id, accounting_book_id, status, status_code, invoice_date,
      internal_document_number, vendor_invoice_number, vendor_id, outstanding_txn_amount, total_txn_amount)
    values ('${'90000000-0000-0000-0000-000000000001'}', ${ORG}, '${BOOK_INR}', 'ACTIVE', 'POSTED', '2026-10-01', 'BILL-INR-1', 'V-1',
      '70000000-0000-0000-0000-000000000001', 200, 200),
           ('${'90000000-0000-0000-0000-000000000002'}', ${ORG}, '${BOOK_USD}', 'ACTIVE', 'POSTED', '2026-10-01', 'BILL-USD-1', 'V-2',
      '70000000-0000-0000-0000-000000000001', 150, 150);
    insert into mfin.ap_invoice_line (id, ap_invoice_id, status, description, line_amount, tax_amount, expense_or_asset_account_id, line_number)
    values (gen_random_uuid(), '90000000-0000-0000-0000-000000000001', 'ACTIVE', 'Consulting INR', 200, 0, '80000000-0000-0000-0000-000000000001', 1),
           (gen_random_uuid(), '90000000-0000-0000-0000-000000000002', 'ACTIVE', 'Consulting USD', 150, 0, '80000000-0000-0000-0000-000000000001', 1)`)

  // ── THE DEFECT, current (unpatched) bodies, real SQL: ────────────────────────────────
  await db.exec(`${LIST_COLLECTIONS_BEFORE}\n${COLLECTIONS_SUMMARY_BEFORE}\n${LIST_EXPENSES_BEFORE}`)
  const before = (await q(db, `select mfin.fn_mfin_collections_summary('{}'::jsonb) r`))[0].r
  // BOOK_INR was created first, so fn_mfin_resolve_book(org, null) defaults to it: 'INR'.
  // The USD invoice (500 outstanding) is organization_id-scoped only, so it is silently
  // summed in alongside the INR one (1000 - 1000 paid = 0 outstanding) -- here the USD
  // invoice is the only unpaid one in the default-book call's blind spot sum.
  expect('DEFECT (current/unpatched): collections summary sums the USD invoice into the default INR book\'s total, mislabelled "INR"',
    { currency: before.currency, totalOutstanding: before.totalOutstanding },
    { currency: 'INR', totalOutstanding: 500 })

  const beforeList = (await q(db, `select mfin.fn_mfin_list_collections('{}'::jsonb) r`))[0].r
  expect('DEFECT (current/unpatched): collections list returns the USD invoice row under a response labelled "INR"',
    { currency: beforeList.currency, rows: beforeList.rows.length }, { currency: 'INR', rows: 1 })

  const beforeExpenses = (await q(db, `select mfin.fn_mfin_list_expenses('{}'::jsonb) r`))[0].r
  expect('DEFECT (current/unpatched): expenses list returns both the INR and USD bills under a response labelled "INR"',
    { currency: beforeExpenses.currency, rows: beforeExpenses.rows.length }, { currency: 'INR', rows: 2 })

  console.log(`PART A (current behaviour): ${failed} failed so far`)
}

// A lighter schema than setupDb()'s: only what P12 and the 006 fix touch (no identity/
// tenant-FK stubs, no invoice/receipt creation cores — those are PART A's concern). `eol`
// converts every function body (collections/expenses only) to CRLF or leaves it LF, matching
// production's documented split (C16_DRIFT.md #8) before creating it, so the preflight in
// both P12 and the 006 fix sees the line ending it is meant to detect.
const setupCollectionsSchema = async (eol) => {
  const conv = eol === 'crlf' ? toCRLF : (s) => s
  const db = new PGlite()
  await db.exec(`
create role authenticated; create role anon; create role service_role;
create schema mfin;
create table mfin.accounting_book (id uuid primary key, organization_id bigint, legal_entity_id uuid,
  book_code text, functional_currency_code text, status text default 'ACTIVE', created_at timestamptz default now());
create function mfin.fn_mfin_read_org(text) returns bigint language sql as 'select ${ORG}::bigint';
create function mfin.fn_mfin_resolve_book(bigint, text) returns uuid language plpgsql as $$
declare v_book uuid; v_code text := nullif(btrim(coalesce($2, '')), '');
begin
  if v_code is not null then
    select ab.id into v_book from mfin.accounting_book ab where ab.organization_id = $1 and upper(ab.book_code) = upper(v_code)
    order by (ab.status = 'ACTIVE') desc, ab.created_at limit 1;
    return v_book;
  end if;
  select ab.id into v_book from mfin.accounting_book ab where ab.organization_id = $1 and ab.status = 'ACTIVE' order by ab.created_at, ab.id limit 1;
  return v_book;
end $$;
create function mfin.fn_mfin_aging_bucket(int) returns text language sql as
  $$ select case when $1 <= 0 then 'current' when $1 <= 30 then '1-30' when $1 <= 60 then '31-60' when $1 <= 90 then '61-90' else '90+' end $$;
create function mfin.fn_mfin_query_date(jsonb, text) returns date language sql as $$ select nullif($1->>$2, '')::date $$;
create table mfin.ar_invoice (id uuid primary key default gen_random_uuid(), organization_id bigint, accounting_book_id uuid,
  invoice_number text, customer_id uuid, invoice_date date, due_date date, total_txn_amount numeric, outstanding_txn_amount numeric,
  status text, status_code text);
create table mfin.customer (id uuid primary key default gen_random_uuid(), customer_name text);
create table mfin.receipt (id uuid primary key default gen_random_uuid(), organization_id bigint, accounting_book_id uuid,
  transaction_amount numeric, receipt_date date, status text, status_code text);
create table mfin.receipt_allocation (receipt_id uuid, allocated_txn_amount numeric, status text);
create table mfin.ap_invoice (id uuid primary key default gen_random_uuid(), organization_id bigint, accounting_book_id uuid,
  status text, status_code text, invoice_date date, internal_document_number text, vendor_invoice_number text, vendor_id uuid,
  outstanding_txn_amount numeric, total_txn_amount numeric);
create table mfin.ap_invoice_line (id uuid primary key default gen_random_uuid(), ap_invoice_id uuid, status text,
  description text, line_amount numeric, tax_amount numeric, expense_or_asset_account_id uuid, line_number int);
create table mfin.account (id uuid primary key default gen_random_uuid(), account_type_code text, account_code text, account_name text);
create table mfin.vendor (id uuid primary key default gen_random_uuid(), vendor_name text);
`)
  await db.exec(conv(LIST_COLLECTIONS_BEFORE))
  await db.exec(conv(COLLECTIONS_SUMMARY_BEFORE))
  await db.exec(conv(LIST_EXPENSES_BEFORE))
  await db.exec(`
    revoke all on function mfin.fn_mfin_list_collections(jsonb) from public;
    revoke all on function mfin.fn_mfin_collections_summary(jsonb) from public;
    revoke all on function mfin.fn_mfin_list_expenses(jsonb) from public;
    grant execute on function mfin.fn_mfin_list_collections(jsonb) to authenticated;
    grant execute on function mfin.fn_mfin_collections_summary(jsonb) to authenticated;
    grant execute on function mfin.fn_mfin_list_expenses(jsonb) to authenticated;
  `)
  return db
}

const seedCrossBookCollectionsData = async (db) => {
  await db.exec(`
insert into mfin.accounting_book (id, organization_id, legal_entity_id, book_code, functional_currency_code, created_at)
  values ('${BOOK_INR}', ${ORG}, '${LE_INR}', 'INR-BOOK', 'INR', now() - interval '2 days'),
         ('${BOOK_USD}', ${ORG}, '${LE_USD}', 'USD-BOOK', 'USD', now() - interval '1 day');
insert into mfin.customer values ('${CUSTOMER}', 'Acme Global');
insert into mfin.vendor (id, vendor_name) values ('70000000-0000-0000-0000-000000000001', 'Acme Vendor');
insert into mfin.account (id, account_type_code, account_code, account_name) values ('80000000-0000-0000-0000-000000000001', 'EXPENSE', '6000', 'Consulting');
-- BOOK_INR: a POSTED invoice (1000 outstanding), a DRAFT invoice (300 -- P12's POSTED-only
-- filter must still exclude it), and an unapplied POSTED receipt (400, today) for the band.
insert into mfin.ar_invoice (id, organization_id, accounting_book_id, invoice_number, customer_id, invoice_date, due_date,
  total_txn_amount, outstanding_txn_amount, status, status_code) values
  (gen_random_uuid(), ${ORG}, '${BOOK_INR}', 'INV-INR-POSTED', '${CUSTOMER}', current_date - 10, current_date - 5, 1000, 1000, 'ACTIVE', 'POSTED'),
  (gen_random_uuid(), ${ORG}, '${BOOK_INR}', 'INV-INR-DRAFT', '${CUSTOMER}', current_date - 10, current_date - 5, 300, 300, 'ACTIVE', 'DRAFT');
insert into mfin.receipt (id, organization_id, accounting_book_id, transaction_amount, receipt_date, status, status_code)
  values (gen_random_uuid(), ${ORG}, '${BOOK_INR}', 400, current_date, 'ACTIVE', 'POSTED');
-- BOOK_USD: a POSTED invoice (500 outstanding) and its own unapplied POSTED receipt (200) --
-- neither must leak into the INR book's totals or unappliedReceipts.
insert into mfin.ar_invoice (id, organization_id, accounting_book_id, invoice_number, customer_id, invoice_date, due_date,
  total_txn_amount, outstanding_txn_amount, status, status_code) values
  (gen_random_uuid(), ${ORG}, '${BOOK_USD}', 'INV-USD-POSTED', '${CUSTOMER}', current_date - 10, current_date - 5, 500, 500, 'ACTIVE', 'POSTED');
insert into mfin.receipt (id, organization_id, accounting_book_id, transaction_amount, receipt_date, status, status_code)
  values (gen_random_uuid(), ${ORG}, '${BOOK_USD}', 200, current_date, 'ACTIVE', 'POSTED');
-- One AP bill per book, for fn_mfin_list_expenses.
insert into mfin.ap_invoice (id, organization_id, accounting_book_id, status, status_code, invoice_date,
  internal_document_number, vendor_invoice_number, vendor_id, outstanding_txn_amount, total_txn_amount) values
  ('90000000-0000-0000-0000-000000000001', ${ORG}, '${BOOK_INR}', 'ACTIVE', 'POSTED', current_date, 'BILL-INR-1', 'V-1',
    '70000000-0000-0000-0000-000000000001', 200, 200),
  ('90000000-0000-0000-0000-000000000002', ${ORG}, '${BOOK_USD}', 'ACTIVE', 'POSTED', current_date, 'BILL-USD-1', 'V-2',
    '70000000-0000-0000-0000-000000000001', 150, 150);
insert into mfin.ap_invoice_line (id, ap_invoice_id, status, description, line_amount, tax_amount, expense_or_asset_account_id, line_number) values
  (gen_random_uuid(), '90000000-0000-0000-0000-000000000001', 'ACTIVE', 'Consulting INR', 200, 0, '80000000-0000-0000-0000-000000000001', 1),
  (gen_random_uuid(), '90000000-0000-0000-0000-000000000002', 'ACTIVE', 'Consulting USD', 150, 0, '80000000-0000-0000-0000-000000000001', 1);
`)
}

for (const eol of ['lf', 'crlf']) {
  const kind = eol.toUpperCase()

  // ──────────────────────────────────────────────────────────────────────────────────────
  // PART B — apply the fix BEFORE P12: must refuse cleanly, by name.
  // ──────────────────────────────────────────────────────────────────────────────────────
  {
    const db = await setupCollectionsSchema(eol)
    await expectThrows(`[${kind}] mfin_006_01 applied before P12 is refused`,
      () => db.exec(FIX_SQL),
      'Apply mfin_p12_collections_posted_and_unapplied_PROPOSED.sql FIRST')
  }

  // ──────────────────────────────────────────────────────────────────────────────────────
  // PART C — P12 then the fix, in the required order: the cross-book defect is fixed AND
  // P12's own behaviour (POSTED-only, unapplied receipts) is preserved and now book-scoped.
  // ──────────────────────────────────────────────────────────────────────────────────────
  {
    const db = await setupCollectionsSchema(eol)
    await db.exec(P12_SQL)
    await db.exec(FIX_SQL)
    await seedCrossBookCollectionsData(db)

    const defaultSummary = (await q(db, `select mfin.fn_mfin_collections_summary('{}'::jsonb) r`))[0].r
    expect(`[${kind}] default (INR) book: POSTED-only preserved (DRAFT 300 excluded), USD 500 NOT mixed in, unapplied receipts scoped to INR only`,
      { currency: defaultSummary.currency, totalOutstanding: defaultSummary.totalOutstanding,
        unappliedReceipts: defaultSummary.unappliedReceipts, netOutstanding: defaultSummary.netOutstanding },
      { currency: 'INR', totalOutstanding: 1000, unappliedReceipts: 400, netOutstanding: 600 })

    const usdSummary = (await q(db, `select mfin.fn_mfin_collections_summary('{"bookCode":"USD-BOOK"}'::jsonb) r`))[0].r
    expect(`[${kind}] USD book: its own POSTED invoice and its own unapplied receipt only, correctly labelled "USD"`,
      { currency: usdSummary.currency, totalOutstanding: usdSummary.totalOutstanding,
        unappliedReceipts: usdSummary.unappliedReceipts, netOutstanding: usdSummary.netOutstanding },
      { currency: 'USD', totalOutstanding: 500, unappliedReceipts: 200, netOutstanding: 300 })

    const defaultList = (await q(db, `select mfin.fn_mfin_list_collections('{}'::jsonb) r`))[0].r
    expect(`[${kind}] collections list, default book: only the POSTED INR invoice (DRAFT and USD both excluded)`,
      { currency: defaultList.currency, rows: defaultList.rows.length, invoiceNumber: defaultList.rows[0]?.invoiceNumber },
      { currency: 'INR', rows: 1, invoiceNumber: 'INV-INR-POSTED' })

    const defaultExpenses = (await q(db, `select mfin.fn_mfin_list_expenses('{}'::jsonb) r`))[0].r
    expect(`[${kind}] expenses list, default book: only the INR bill`,
      { currency: defaultExpenses.currency, rows: defaultExpenses.rows.length }, { currency: 'INR', rows: 1 })
    const usdExpenses = (await q(db, `select mfin.fn_mfin_list_expenses('{"bookCode":"USD-BOOK"}'::jsonb) r`))[0].r
    expect(`[${kind}] expenses list, USD book: only the USD bill, labelled "USD"`,
      { currency: usdExpenses.currency, rows: usdExpenses.rows.length }, { currency: 'USD', rows: 1 })

    // ── Rollback: restores P12's after-bodies exactly, not the pre-P12 ones. ──────────────
    await db.exec(ROLLBACK_SQL)
    const p12AfterMd5 = { lf: { lc: '6a5b6fb6ac692e604082e839f0279a48', cs: 'cc5c198e4dcf2b18a2e1ffa59512a567' },
                           crlf: { lc: '7f47244e92224c95083aae42e36a54ed', cs: '88c93f6d333befbf9b4c80869dc91fa6' } }[eol]
    const leBeforeMd5 = { lf: '4a9faf767b70d01649f31b802f27db8c', crlf: 'ed8e2f0c6df97fc4d4fae842d0af49fe' }[eol]
    const rolledBack = await q(db, `select proname, md5(prosrc) md5 from pg_proc
      where proname in ('fn_mfin_list_collections', 'fn_mfin_collections_summary', 'fn_mfin_list_expenses') order by proname`)
    const byName = Object.fromEntries(rolledBack.map((r) => [r.proname, r.md5]))
    expect(`[${kind}] rollback restores P12's after-bodies exactly (not pre-P12), and list_expenses to its own original body`,
      byName,
      { fn_mfin_collections_summary: p12AfterMd5.cs, fn_mfin_list_collections: p12AfterMd5.lc, fn_mfin_list_expenses: leBeforeMd5 })
  }
}

console.log(`PART B/C (order refusal, P12+fix, rollback): ${failed} failed so far`)

console.log(failed === 0 ? `ALL PASSED` : `${failed} FAILED`)
process.exit(failed === 0 ? 0 : 1)

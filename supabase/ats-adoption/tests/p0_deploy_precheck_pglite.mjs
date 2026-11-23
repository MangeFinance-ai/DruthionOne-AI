/* global process, console, URL */
// P0 deployment pre-check — PGlite run of supabase/ats-adoption/P0_DEPLOY_PRECHECK_QUERY.sql
// against a database seeded to look like "only P11c is applied" (P11c itself touches
// fn_mfin_run_report, which none of the three pre-checks reference, so its own state is
// irrelevant here — what matters is that P12, mfin_006_01 and P06G2 are all still pending).
//
// NOTE ON "ALL-TRUE": step 2 (mfin_006_01) genuinely requires step 1 (P12) to have already
// run — mfin_006_01's own preflight refuses outright if it hasn't (proven in
// mfin_006_fx_validation_pglite.mjs). A pre-check that reported step 2 "ok" before P12 has
// run would be a false positive — exactly the kind of mistake this file exists to prevent —
// so at the "only P11c" baseline this test asserts step 1 and step 3 are ok and step 2 is
// NOT yet ok ("P12 has not been applied yet"), not literally all three simultaneously. Once
// step 1 is applied, re-running the same query turns step 2 ok. Each step's flag turns false
// again immediately after that step is applied, so it cannot be run twice by mistake.
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/p0_deploy_precheck_pglite.mjs

import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'

const reportingMig = fs.readFileSync(ROOT + 'supabase/migrations/20260930232000_mfin_reporting_and_dashboard.sql', 'utf8')
const lifecycleMig = fs.readFileSync(ROOT + 'supabase/migrations/20260930233000_mfin_document_lifecycle.sql', 'utf8')
const PRECHECK_SQL = fs.readFileSync(A + 'P0_DEPLOY_PRECHECK_QUERY.sql', 'utf8')
const P12_SQL = fs.readFileSync(A + 'mfin_p12_collections_posted_and_unapplied_PROPOSED.sql', 'utf8')
const FIX_SQL = fs.readFileSync(A + 'mfin_006_01_collections_expenses_book_scope_PROPOSED.sql', 'utf8')
const P06G2_SQL = fs.readFileSync(A + 'mfin_p06g2_01_recon_history_PROPOSED.sql', 'utf8')

const wholeLower = (src, name) => {
  const i = src.indexOf(`create or replace function mfin.${name}(`)
  if (i < 0) throw new Error(`not found: ${name}`)
  const ends = [src.indexOf('end $$;', i) + 7, src.indexOf('\n$$;', i) + 4].filter((k) => k > i + 10)
  return src.slice(i, Math.min(...ends))
}
const LIST_COLLECTIONS_BEFORE = wholeLower(reportingMig, 'fn_mfin_list_collections')
const COLLECTIONS_SUMMARY_BEFORE = wholeLower(reportingMig, 'fn_mfin_collections_summary')
const LIST_EXPENSES_BEFORE = wholeLower(lifecycleMig, 'fn_mfin_list_expenses')

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}

const ORG = 221
const db = new PGlite()
const q = async (sql) => (await db.query(sql)).rows
const precheck = async () => {
  const rows = await q(PRECHECK_SQL)
  return Object.fromEntries(rows.map((r) => [r.step, r.ok]))
}

await db.exec(`
create role authenticated; create role anon; create role service_role;
create schema mfin; create schema admin;

-- ── Objects P12 / mfin_006_01's own preflights check. ────────────────────────────────────
create table mfin.accounting_book (id uuid primary key, organization_id bigint, legal_entity_id uuid,
  book_code text, functional_currency_code text, status text default 'ACTIVE', created_at timestamptz default now());
create function mfin.fn_mfin_read_org(text) returns bigint language sql as 'select ${ORG}::bigint';
create function mfin.fn_mfin_resolve_book(bigint, text) returns uuid language sql as $$ select null::uuid $$;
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
${LIST_COLLECTIONS_BEFORE}
${COLLECTIONS_SUMMARY_BEFORE}
${LIST_EXPENSES_BEFORE}
revoke all on function mfin.fn_mfin_list_collections(jsonb) from public;
revoke all on function mfin.fn_mfin_collections_summary(jsonb) from public;
revoke all on function mfin.fn_mfin_list_expenses(jsonb) from public;
grant execute on function mfin.fn_mfin_list_collections(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_collections_summary(jsonb) to authenticated;
grant execute on function mfin.fn_mfin_list_expenses(jsonb) to authenticated;

-- ── Objects P06G2's own preflight checks (confirmed live 2026-10-30 -- C5-C8/C11/C12/C12b). ──
create table mfin.bank_reconciliation (id uuid primary key default gen_random_uuid(), organization_id bigint);
create table mfin.bank_reconciliation_event (id uuid primary key default gen_random_uuid(), organization_id bigint,
  reconciliation_id uuid, action text, actor uuid, at timestamptz, payload jsonb);
alter table mfin.bank_reconciliation_event enable row level security;
create function admin.fn_session_must_change_password() returns boolean language sql as 'select false';
`)

// ── Baseline: only P11c is applied (none of these three touch what P11c changes). ─────────
{
  const result = await precheck()
  expect('baseline (only P11c applied): step 1 (P12) is ok', result['1'], true)
  expect('baseline: step 2 (mfin_006_01) is NOT ok -- P12 has not run yet', result['2'], false)
  expect('baseline: step 3 (P06G2) is ok', result['3'], true)
}

// ── Apply P12. ─────────────────────────────────────────────────────────────────────────────
await db.exec(P12_SQL)
{
  const result = await precheck()
  expect('after P12: step 1 is no longer ok (cannot be run twice)', result['1'], false)
  expect('after P12: step 2 is now ok', result['2'], true)
  expect('after P12: step 3 is unaffected, still ok', result['3'], true)
}

// ── Apply mfin_006_01. ──────────────────────────────────────────────────────────────────────
await db.exec(FIX_SQL)
{
  const result = await precheck()
  expect('after mfin_006_01: step 1 still not ok', result['1'], false)
  expect('after mfin_006_01: step 2 is no longer ok (cannot be run twice)', result['2'], false)
  expect('after mfin_006_01: step 3 is unaffected, still ok', result['3'], true)
}

// ── Apply P06G2. ─────────────────────────────────────────────────────────────────────────────
await db.exec(P06G2_SQL)
{
  const result = await precheck()
  expect('after P06G2: step 3 is no longer ok (cannot be run twice)', result['3'], false)
  expect('after P06G2: steps 1 and 2 remain not ok (already applied earlier)', { s1: result['1'], s2: result['2'] }, { s1: false, s2: false })
}

console.log(failed === 0 ? 'ALL PASSED' : `${failed} FAILED`)
process.exit(failed === 0 ? 0 : 1)

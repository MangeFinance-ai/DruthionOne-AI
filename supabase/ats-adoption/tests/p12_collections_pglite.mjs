/* global process, console, URL */
// P12 — PGlite run of mfin_p12_collections_posted_and_unapplied_PROPOSED.sql and its rollback, on the live bodies of
// mfin.fn_mfin_list_collections / mfin.fn_mfin_collections_summary rebuilt from the repository (20260930232000, never
// rewritten since) in BOTH line-ending forms — production's is not recorded, so the PROPOSED pins both and this run
// proves both. Only PGlite is needed:
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/p12_collections_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const mig = fs.readFileSync(ROOT + 'supabase/migrations/20260930232000_mfin_reporting_and_dashboard.sql', 'utf8')
// A function's whole CREATE statement: plpgsql bodies end "end $$;", sql bodies end with a bare "$$;" line.
const whole = (name) => {
  const i = mig.indexOf(`create or replace function mfin.${name}(`)
  const ends = [mig.indexOf('end $$;', i) + 7, mig.indexOf('\n$$;', i) + 4].filter((k) => k > i + 10)
  return mig.slice(i, Math.min(...ends))
}
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

for (const eol of ['\r\n', '\n']) {
  const kind = eol === '\r\n' ? 'CRLF' : 'LF'
  const db = new PGlite()
  const q = async (s) => (await db.query(s)).rows
  await db.exec(`
create role authenticated; create role anon;
create schema mfin; create schema admin;
create table mfin.accounting_book (id uuid primary key, functional_currency_code text);
create table mfin.customer (id uuid primary key, customer_name text);
create table mfin.ar_invoice (id uuid primary key, organization_id bigint, invoice_number text, customer_id uuid, invoice_date date, due_date date,
  total_txn_amount numeric, outstanding_txn_amount numeric, status text, status_code text);
create table mfin.receipt (id uuid primary key, organization_id bigint, transaction_amount numeric, receipt_date date, status text, status_code text);
create table mfin.receipt_allocation (receipt_id uuid, allocated_txn_amount numeric, status text);
create function mfin.fn_mfin_read_org(text) returns bigint language sql as 'select 221::bigint';
create function mfin.fn_mfin_resolve_book(bigint, text) returns uuid language sql as $$ select 'b0000000-0000-0000-0000-000000000001'::uuid $$;
${whole('fn_mfin_query_date')}
${whole('fn_mfin_aging_bucket')}
insert into mfin.accounting_book values ('b0000000-0000-0000-0000-000000000001', 'INR');
insert into mfin.customer values ('c0000000-0000-0000-0000-000000000001', 'Acme');
-- A POSTED invoice 4,000 (outstanding), a POSTED paid one (0), a DRAFT 777; another org's POSTED invoice (never shown).
insert into mfin.ar_invoice values
 ('a0000000-0000-0000-0000-000000000001', 221, 'INV-1', 'c0000000-0000-0000-0000-000000000001', current_date - 40, current_date - 10, 4000, 4000, 'ACTIVE', 'POSTED'),
 ('a0000000-0000-0000-0000-000000000002', 221, 'INV-2', 'c0000000-0000-0000-0000-000000000001', current_date - 40, current_date - 10, 900, 0, 'ACTIVE', 'POSTED'),
 ('a0000000-0000-0000-0000-000000000003', 221, 'DRAFT-3', 'c0000000-0000-0000-0000-000000000001', current_date - 5, current_date + 25, 777, 777, 'ACTIVE', 'DRAFT'),
 ('a0000000-0000-0000-0000-000000000004', 999, 'OTHER-4', 'c0000000-0000-0000-0000-000000000001', current_date - 5, current_date + 25, 50, 50, 'ACTIVE', 'POSTED');
-- Receipts: 1,000 with 600 applied (400 unapplied); 500 unapplied; 300 fully applied; a VOID 999; a future-dated 200;
-- another org's 70.
insert into mfin.receipt values
 ('e0000000-0000-0000-0000-000000000001', 221, 1000, current_date - 3, 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000002', 221, 500, current_date - 2, 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000003', 221, 300, current_date - 2, 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000004', 221, 999, current_date - 2, 'ACTIVE', 'VOID'),
 ('e0000000-0000-0000-0000-000000000005', 221, 200, current_date + 3, 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000006', 999, 70, current_date - 1, 'ACTIVE', 'POSTED');
insert into mfin.receipt_allocation values ('e0000000-0000-0000-0000-000000000001', 600, 'ACTIVE'), ('e0000000-0000-0000-0000-000000000001', 100, 'REVERSED'),
  ('e0000000-0000-0000-0000-000000000003', 300, 'ACTIVE');
`)
  for (const fn of ['fn_mfin_list_collections', 'fn_mfin_collections_summary']) {
    const def = whole(fn)
    const j = def.indexOf('as $$') + 5
    const src = def.slice(j, def.lastIndexOf('end $$;') + 4).replace(/\r\n/g, '\n').replace(/\n/g, eol)
    await db.exec(def.slice(0, j - 2) + '$fn$' + src + '$fn$;')
    await db.exec(`revoke all on function mfin.${fn}(jsonb) from public; grant execute on function mfin.${fn}(jsonb) to authenticated;`)
  }
  const md5s = async () => (await q(`select proname, md5(prosrc) m from pg_proc where proname in ('fn_mfin_list_collections', 'fn_mfin_collections_summary') order by 1`)).map(r => r.m)
  const before = await md5s()
  const list = async () => (await q(`select mfin.fn_mfin_list_collections('{"pageSize":200}') r`))[0].r
  const sum = async () => (await q(`select mfin.fn_mfin_collections_summary('{}') r`))[0].r
  const listBefore = await list(), sumBefore = await sum()
  expect(`${kind} before: the DRAFT is listed and counted`, [listBefore.rows.map(r => r.invoiceNumber).sort(), Number(sumBefore.totalOutstanding), sumBefore.unappliedReceipts],
    [['DRAFT-3', 'INV-1'], 4777, undefined])

  try { await db.exec(fs.readFileSync(A + 'mfin_p12_collections_posted_and_unapplied_PROPOSED.sql', 'utf8')); console.log(`✔ ${kind} PROPOSED applied`) }
  catch (e) { failed++; console.log(`✘ ${kind} PROPOSED FAILED:`, e.message, e.where || ''); await db.exec('rollback').catch(() => {}) }
  const la = await list(), sa = await sum()
  expect(`${kind} after: the list holds the POSTED invoice only`, la.rows.map(r => r.invoiceNumber), ['INV-1'])
  expect(`${kind} after: the band — invoices POSTED only; unapplied 400 + 500 (applied, VOID, future, other org ignored); net`,
    [Number(sa.totalOutstanding), Number(sa.overdueAmount), Number(sa.invoiceCount), Number(sa.unappliedReceipts), Number(sa.unappliedReceiptCount), Number(sa.netOutstanding), sa.currency],
    [4000, 4000, 1, 900, 2, 3100, 'INR'])
  expect(`${kind} after: the existing keys are all still there`, ['totalOutstanding', 'overdueAmount', 'invoiceCount', 'currency', 'buckets'].every(k => k in sa), true)

  try { await db.exec(fs.readFileSync(A + 'rollbacks/mfin_p12_collections_posted_and_unapplied_PROPOSED_rollback.sql', 'utf8')); console.log(`✔ ${kind} ROLLBACK applied`) }
  catch (e) { failed++; console.log(`✘ ${kind} ROLLBACK FAILED:`, e.message, e.where || ''); await db.exec('rollback').catch(() => {}) }
  expect(`${kind} rolled back: both md5s are the pre-P12 ones`, await md5s(), before)
  expect(`${kind} rolled back: byte-identical output`, [JSON.stringify(await list()), JSON.stringify(await sum())], [JSON.stringify(listBefore), JSON.stringify(sumBefore)])
  let second = 'ran'
  try { await db.exec(fs.readFileSync(A + 'rollbacks/mfin_p12_collections_posted_and_unapplied_PROPOSED_rollback.sql', 'utf8')) }
  catch (e) { second = e.message.includes('drift') ? 'refused (drift)' : e.message; await db.exec('rollback').catch(() => {}) }
  expect(`${kind} a second rollback is refused`, second, 'refused (drift)')
}
console.log(failed ? `${failed} FAILED` : 'ALL PASSED'); process.exit(failed ? 1 : 0)

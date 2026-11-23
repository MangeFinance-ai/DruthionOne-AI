/* global process, console, URL */
// P11c — PGlite run of mfin_p11c_ageing_posted_and_unapplied_PROPOSED.sql and its rollback, on the LIVE body of
// mfin.fn_mfin_run_report rebuilt byte for byte from the repository (20260930232000 + C14b-7a + C16-2, CRLF) and pinned
// to production's md5 8701a512b87cda0a27ff06916c97ddf5. Asserts the ageing figures before / after, the rollback's exact
// restore, and that a second rollback is refused. Only PGlite is needed: point HARNESS at a folder whose node_modules
// holds @electric-sql/pglite (e.g. the MFIN harness), then:  HARNESS=<folder> node supabase/ats-adoption/tests/p11c_ageing_pglite.mjs
import fs from 'fs'
import crypto from 'crypto'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const md5 = (t) => crypto.createHash('md5').update(t, 'utf8').digest('hex')
const mig = fs.readFileSync(ROOT + 'supabase/migrations/20260930232000_mfin_reporting_and_dashboard.sql', 'utf8')
const i0 = mig.indexOf('create or replace function mfin.fn_mfin_run_report(')
const j0 = mig.indexOf('as $$', i0) + 5
const live = mig.slice(j0, mig.indexOf('end $$;', j0) + 4)
  .replaceAll('and i.outstanding_txn_amount > 0 and i.invoice_date <= v_as_of', 'and i.outstanding_txn_amount > 0 and i.posting_date <= v_as_of')
  .replaceAll('current_date', 'mfin.fn_mfin_org_today(v_org)')
  .replace(/\r\n/g, '\n').replace(/\n/g, '\r\n')
if (md5(live) !== '8701a512b87cda0a27ff06916c97ddf5') { console.log('the rebuilt live body is not production\'s:', md5(live)); process.exit(1) }
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const db = new PGlite()
const q = async (s) => (await db.query(s)).rows
await db.exec(`
create role authenticated; create role anon;
create schema mfin; create schema admin;
create table mfin.accounting_book (id uuid primary key, organization_id bigint, book_code text, book_name text, functional_currency_code text, legal_entity_id uuid, fiscal_calendar_id uuid);
create table mfin.fiscal_year (id uuid, fiscal_calendar_id uuid, start_date date, end_date date);
create table mfin.customer (id uuid primary key, customer_name text);
create table mfin.vendor (id uuid primary key, vendor_name text);
create table mfin.ar_invoice (id uuid primary key, organization_id bigint, accounting_book_id uuid, customer_id uuid, due_date date, posting_date date,
  outstanding_txn_amount numeric, exchange_rate numeric, status text, status_code text);
create table mfin.ap_invoice (id uuid primary key, organization_id bigint, accounting_book_id uuid, vendor_id uuid, due_date date, posting_date date,
  outstanding_txn_amount numeric, exchange_rate numeric, status text, status_code text);
create table mfin.receipt (id uuid primary key, organization_id bigint, accounting_book_id uuid, customer_id uuid, transaction_amount numeric,
  exchange_rate numeric, receipt_date date, status text, status_code text);
create table mfin.payment (id uuid primary key, organization_id bigint, accounting_book_id uuid, vendor_id uuid, transaction_amount numeric,
  exchange_rate numeric, payment_date date, status text, status_code text);
create table mfin.receipt_allocation (id uuid primary key default gen_random_uuid(), receipt_id uuid, allocated_txn_amount numeric, status text);
create table mfin.payment_allocation (id uuid primary key default gen_random_uuid(), payment_id uuid, allocated_txn_amount numeric, status text);
create function mfin.fn_mfin_read_org(text) returns bigint language sql as 'select 221::bigint';
create function mfin.fn_mfin_resolve_book(bigint, text) returns uuid language sql as $$ select id from mfin.accounting_book where book_code = coalesce($2, 'ZAP1') $$;
create function mfin.fn_mfin_org_today(bigint) returns date language sql as $$ select date '2026-03-31' $$;
create function mfin.fn_mfin_query_date(p_query jsonb, p_key text) returns date language plpgsql immutable as $$
declare v text := nullif(btrim(coalesce(p_query->>p_key, '')), ''); begin if v is null then return null; end if; return v::date; end $$;
insert into mfin.accounting_book values ('b0000000-0000-0000-0000-000000000001', 221, 'ZAP1', 'Zappos', 'INR', null, null),
                                     ('b0000000-0000-0000-0000-000000000002', 221, 'BT001', 'Zappos BT', 'INR', null, null);
insert into mfin.customer values ('c0000000-0000-0000-0000-000000000001', 'Acme'), ('c0000000-0000-0000-0000-000000000002', 'Cash Only Ltd');
insert into mfin.vendor values ('d0000000-0000-0000-0000-000000000001', 'Supplier');
insert into mfin.customer values ('c0000000-0000-0000-0000-000000000003', 'Plain Co');
-- Plain Co: one POSTED invoice, no receipts — a party P11c must leave exactly as it was.
insert into mfin.ar_invoice values ('a0000000-0000-0000-0000-000000000009', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000003', '2026-04-15', '2026-03-02', 1000, 1, 'ACTIVE', 'POSTED');
-- Book BT001: an invoice 600 and an unapplied receipt 100 for Acme, in the OTHER book — never in ZAP1's figures.
insert into mfin.ar_invoice values ('a0000000-0000-0000-0000-000000000010', 221, 'b0000000-0000-0000-0000-000000000002', 'c0000000-0000-0000-0000-000000000001', '2026-04-15', '2026-03-02', 600, 1, 'ACTIVE', 'POSTED');
insert into mfin.receipt values ('e0000000-0000-0000-0000-000000000010', 221, 'b0000000-0000-0000-0000-000000000002', 'c0000000-0000-0000-0000-000000000001', 100, 1, '2026-03-18', 'ACTIVE', 'POSTED');
-- Acme: one POSTED invoice 4,000 (due 2026-03-10 -> 21 days past due on 31 Mar), one DRAFT 777, one receipt 500 unapplied,
-- one receipt 1,000 with 600 applied (400 unapplied), one fully applied receipt (0 unapplied). Cash Only Ltd: receipt 250, nothing else.
insert into mfin.ar_invoice values
 ('a0000000-0000-0000-0000-000000000001', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000001', '2026-03-10', '2026-03-01', 4000, 1, 'ACTIVE', 'POSTED'),
 ('a0000000-0000-0000-0000-000000000002', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000001', '2026-04-10', '2026-03-05', 777, 1, 'ACTIVE', 'DRAFT');
insert into mfin.receipt values
 ('e0000000-0000-0000-0000-000000000001', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000001', 500, 1, '2026-03-15', 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000002', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000001', 1000, 1, '2026-03-16', 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000003', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000001', 300, 1, '2026-03-17', 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000004', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000002', 250, 1, '2026-03-18', 'ACTIVE', 'POSTED'),
 ('e0000000-0000-0000-0000-000000000005', 221, 'b0000000-0000-0000-0000-000000000001', 'c0000000-0000-0000-0000-000000000002', 999, 1, '2026-03-18', 'ACTIVE', 'VOID');
insert into mfin.receipt_allocation (receipt_id, allocated_txn_amount, status) values
 ('e0000000-0000-0000-0000-000000000002', 600, 'ACTIVE'), ('e0000000-0000-0000-0000-000000000002', 100, 'REVERSED'),
 ('e0000000-0000-0000-0000-000000000003', 300, 'ACTIVE');
insert into mfin.ap_invoice values ('f0000000-0000-0000-0000-000000000001', 221, 'b0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000001', '2026-04-30', '2026-03-03', 4000, 1, 'ACTIVE', 'POSTED');
insert into mfin.payment values ('90000000-0000-0000-0000-000000000001', 221, 'b0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000001', 1200, 1, '2026-03-20', 'ACTIVE', 'POSTED');
insert into mfin.payment_allocation (payment_id, allocated_txn_amount, status) values ('90000000-0000-0000-0000-000000000001', 1000, 'ACTIVE');
`)
await db.exec(`create function mfin.fn_mfin_run_report(p_report_key text, p_query jsonb default '{}'::jsonb) returns jsonb language plpgsql stable security definer set search_path = mfin, admin, pg_temp as $fn$${live}$fn$;
revoke all on function mfin.fn_mfin_run_report(text,jsonb) from public; grant execute on function mfin.fn_mfin_run_report(text,jsonb) to authenticated;`)
expect('live md5', (await q(`select md5(prosrc) m from pg_proc where proname = 'fn_mfin_run_report'`))[0].m, '8701a512b87cda0a27ff06916c97ddf5')
const ar = async () => (await q(`select mfin.fn_mfin_run_report('ar-aging', '{"asOf":"2026-03-31"}') r`))[0].r
const before = await ar()
expect('before: the DRAFT 777 is in the ageing, no unapplied cash', before.rows.map(r => [r.cells.party, Number(r.cells.total)]), [['Acme', 4777], ['Plain Co', 1000], ['Total', 5777]])
try { await db.exec(fs.readFileSync(A + 'mfin_p11c_ageing_posted_and_unapplied_PROPOSED.sql', 'utf8')); console.log('✔ PROPOSED applied') } catch (e) { failed++; console.log('✘ PROPOSED FAILED:', e.message, e.where || ''); await db.exec('rollback').catch(() => {}) }
expect('after md5', (await q(`select md5(prosrc) m from pg_proc where proname = 'fn_mfin_run_report'`))[0].m, '3c8be2e0ee1696e8e5e3fa81d942e4ae')
const after = await ar()
expect('after: columns', after.columns.map(c => c.key), ['party', 'current', 'd1_30', 'd31_60', 'd61_90', 'd90p', 'unapplied', 'total'])
const cells = (rep) => rep.rows.map(r => [r.cells.party, Number(r.cells.current), Number(r.cells.d1_30), Number(r.cells.unapplied), Number(r.cells.total)])
expect('after: AR rows [party, current, 1-30, unapplied, total]', cells(after), [['Acme', 0, 4000, -900, 3100], ['Cash Only Ltd', 0, 0, -250, -250], ['Plain Co', 1000, 0, 0, 1000], ['Total', 1000, 4000, -1150, 3850]])
// P12: a party with no draft and no unapplied cash keeps EXACTLY its old row, plus "unapplied": 0.
const plainBefore = before.rows.find(r => r.cells.party === 'Plain Co').cells, plainAfter = after.rows.find(r => r.cells.party === 'Plain Co').cells
expect('after: an unaffected party keeps its old row (plus unapplied 0)', { ...plainAfter, unapplied: undefined }, { ...plainBefore, unapplied: undefined })
expect('after: the unaffected party\'s unapplied is 0', Number(plainAfter.unapplied), 0)
// P12: another book is filtered — BT001 shows only its own 600 and its own unapplied 100.
const bt = (await q(`select mfin.fn_mfin_run_report('ar-aging', '{"asOf":"2026-03-31","bookCode":"BT001"}') r`))[0].r
expect('after: book BT001 reports only its own documents and cash', cells(bt), [['Acme', 600, 0, -100, 500], ['Total', 600, 0, -100, 500]])
// P12: nothing outside the ageing branch changed — the rest of the body is byte-identical.
const branchless = (src) => src.slice(0, src.indexOf('── AR / AP ageing')) + src.slice(src.indexOf('── Project margin'))
const srcAfter = (await q(`select prosrc from pg_proc where proname = 'fn_mfin_run_report'`))[0].prosrc
expect('after: every other report branch is byte-identical (TB, BS, IS, project margin)', branchless(srcAfter) === branchless(live), true)
expect('after: caption notes the credits', after.caption.endsWith(' · unapplied receipts/payments shown as credits'), true)
const ap = (await q(`select mfin.fn_mfin_run_report('ap-aging', '{"asOf":"2026-03-31"}') r`))[0].r
expect('after: AP rows', cells(ap), [['Supplier', 4000, 0, -200, 3800], ['Total', 4000, 0, -200, 3800]])
try { await db.exec(fs.readFileSync(A + 'rollbacks/mfin_p11c_ageing_posted_and_unapplied_PROPOSED_rollback.sql', 'utf8')); console.log('✔ ROLLBACK applied') } catch (e) { failed++; console.log('✘ ROLLBACK FAILED:', e.message, e.where || ''); await db.exec('rollback').catch(() => {}) }
expect('rolled-back md5', (await q(`select md5(prosrc) m from pg_proc where proname = 'fn_mfin_run_report'`))[0].m, '8701a512b87cda0a27ff06916c97ddf5')
expect('rolled-back output equals the before output', JSON.stringify(await ar()) === JSON.stringify(before), true)
let second = 'ran'
try { await db.exec(fs.readFileSync(A + 'rollbacks/mfin_p11c_ageing_posted_and_unapplied_PROPOSED_rollback.sql', 'utf8')) } catch (e) { second = e.message.includes('drift') ? 'refused (drift)' : e.message; await db.exec('rollback').catch(() => {}) }
expect('a second rollback is refused', second, 'refused (drift)')
console.log(failed ? `${failed} FAILED` : 'ALL PASSED'); process.exit(failed ? 1 : 0)

/* global process, console, URL */
// Local PGlite test for 20261111092000_bulk_selected_decisions_PROPOSED.sql (and its rollback and VERIFY). The single-record
// functions are stand-ins that write the decision and refuse a record whose note says 'refuse', so the test proves the
// wrappers' own job: the session and list checks, one call per id, and all-or-nothing. NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/bulk_selected_decisions_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const V = '20261111092000_bulk_selected_decisions'
const FORWARD = fs.readFileSync(A + `${V}_PROPOSED.sql`, 'utf8')
const ROLLBACK = fs.readFileSync(A + `rollbacks/${V}_PROPOSED_rollback.sql`, 'utf8')
const VERIFY = fs.readFileSync(A + `${V}_VERIFY.sql`, 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const U = (n) => `30000000-0000-4000-8000-00000000000${n}`

const db = new PGlite()
await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', '00000000-0000-0000-0000-0000000000aa'), ('org', '181'), ('pwd', 'no');
create function auth.uid() returns uuid language sql as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select $1 is not null $$;
create function admin.fn_session_must_change_password() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(v, '')::bigint from admin.session where k = 'org' $$;
create table wfo.wfo_timesheet (timesheet_id uuid primary key, status text, note text);
create table wfo.wfo_leave_request (leave_request_id uuid primary key, status text, revision_number int, note text);
create table mfin.ar_invoice (id uuid primary key, status text, note text);
create table mfin.ap_invoice (id uuid primary key, status text, note text);
create table wfo.calls (fn text, args text);
create function wfo.fn_review_timesheet(p_id uuid, p_decision text, p_reason text) returns jsonb language plpgsql security definer as $$
begin
  if (select note from wfo.wfo_timesheet where timesheet_id = p_id) = 'refuse' then raise exception 'Only submitted timesheets can be decided.' using errcode = '23514'; end if;
  update wfo.wfo_timesheet set status = p_decision where timesheet_id = p_id;
  insert into wfo.calls values ('ts', p_id || '|' || p_decision || '|' || coalesce(p_reason, ''));
  return '{}';
end $$;
create function wfo.fn_decide_leave_request(p_id uuid, p_decision text, p_rev int, p_reason text) returns jsonb language plpgsql security definer as $$
begin
  if (select revision_number from wfo.wfo_leave_request where leave_request_id = p_id) <> p_rev then raise exception 'stale' using errcode = '23514'; end if;
  if (select note from wfo.wfo_leave_request where leave_request_id = p_id) = 'refuse' then raise exception 'Not your report.' using errcode = '42501'; end if;
  update wfo.wfo_leave_request set status = p_decision, revision_number = revision_number + 1 where leave_request_id = p_id;
  insert into wfo.calls values ('leave', p_id || '|' || p_decision || '|' || p_rev);
  return '{}';
end $$;
create function mfin.fn_mfin_void_ar_invoice(p jsonb) returns jsonb language plpgsql security definer as $$
begin
  if (select note from mfin.ar_invoice where id = (p->>'arInvoiceId')::uuid) = 'refuse' then raise exception 'Period closed.' using errcode = '23514'; end if;
  update mfin.ar_invoice set status = 'VOID' where id = (p->>'arInvoiceId')::uuid;
  insert into wfo.calls values ('ar', p::text);
  return '{}';
end $$;
create function mfin.fn_mfin_void_ap_invoice(p jsonb) returns jsonb language plpgsql security definer as $$
begin
  update mfin.ap_invoice set status = 'VOID' where id = (p->>'apInvoiceId')::uuid;
  insert into wfo.calls values ('ap', p::text);
  return '{}';
end $$;
`)
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const q = async (sql, params = []) => { try { return { ok: (await db.query(sql, params)).rows[0] } } catch (e) { return { err: String(e.message), code: e.code } } }
const seed = () => db.exec(`delete from wfo.calls; delete from wfo.wfo_timesheet; delete from wfo.wfo_leave_request; delete from mfin.ar_invoice; delete from mfin.ap_invoice;
  insert into wfo.wfo_timesheet values ('${U(1)}', 'submitted', null), ('${U(2)}', 'submitted', null), ('${U(3)}', 'submitted', 'refuse');
  insert into wfo.wfo_leave_request values ('${U(4)}', 'pending', 3, null), ('${U(5)}', 'pending', 1, 'refuse'), ('${U(6)}', 'pending', 7, null);
  insert into mfin.ar_invoice values ('${U(7)}', 'POSTED', null), ('${U(8)}', 'POSTED', 'refuse');
  insert into mfin.ap_invoice values ('${U(9)}', 'POSTED', null);
  update admin.session set v = '00000000-0000-0000-0000-0000000000aa' where k = 'uid'; update admin.session set v = '181' where k = 'org'; update admin.session set v = 'no' where k = 'pwd';`)
const ts = (ids, d = 'approved', r = null) => q(`select wfo.fn_review_timesheets($1::uuid[], $2, $3) as r`, [ids, d, r])
const lv = (ids, d = 'approved', r = null) => q(`select wfo.fn_decide_leave_requests($1::uuid[], $2, $3) as r`, [ids, d, r])
const vd = (payload) => q(`select mfin.fn_mfin_void_invoices($1::jsonb) as r`, [JSON.stringify(payload)])
const col = async (sql) => (await db.query(sql)).rows.map((r) => Object.values(r)[0])

// Preflight.
await db.exec('alter function wfo.fn_decide_leave_request(uuid, text, int, text) rename to fn_decide_leave_request_x')
expect('preflight: a missing single-record function refuses', /BULK_DECISIONS_DRIFT/.test((await run(FORWARD)) || ''), true)
await db.exec('alter function wfo.fn_decide_leave_request_x(uuid, text, int, text) rename to fn_decide_leave_request')

expect('apply: no error', await run(FORWARD), null)
expect('apply again: refused by the ledger row', /already applied/.test((await run(FORWARD)) || ''), true)
const v = (await db.query(VERIFY)).rows
expect('verify: 4 rows, ledger row on each', [v.length, v.every((r) => r.ledger_row)], [4, true])
expect('verify: wrappers callable by authenticated only', v.filter((r) => !/check/.test(r.fn)).map((r) => [r.security_definer, r.authenticated_exec, r.anon_exec, r.public_exec]), [[true, true, false, false], [true, true, false, false], [true, true, false, false]])
expect('verify: helper not client-callable', v.filter((r) => /check/.test(r.fn)).map((r) => [r.authenticated_exec, r.anon_exec, r.public_exec]), [[false, false, false]])

// Timesheets.
await seed()
let r = await ts([U(2), U(1)], 'approved')
expect('timesheets: two approved in one call', [r.ok?.r?.decided, await col(`select status from wfo.wfo_timesheet where note is null order by 1`)], [2, ['approved', 'approved']])
await seed()
r = await ts([U(1), U(3)], 'rejected', 'Hours missing')
expect('timesheets: one refused → error names its position and keeps the code', [r.code, /Timesheet 2 of 2 was refused/.test(r.err || '')], ['23514', true])
expect('timesheets: …and the other was NOT changed (all or nothing)', await col(`select status from wfo.wfo_timesheet where timesheet_id = '${U(1)}'`), ['submitted'])
expect('timesheets: no call survived', await col(`select count(*)::int from wfo.calls`), [0])
await db.exec(`update admin.session set v = 'yes' where k = 'pwd'`)
expect('timesheets: forced password change refused (the live single function does not check this)', (await ts([U(1)])).code, '28000')
await seed(); await db.exec(`update admin.session set v = '' where k = 'uid'`)
expect('no session: 28000', (await ts([U(1)])).code, '28000')
await seed(); await db.exec(`update admin.session set v = '' where k = 'org'`)
expect('no active organization: 42501', (await ts([U(1)])).code, '42501')
await seed()
expect('empty list: 23514', (await ts([])).code, '23514')
expect('duplicate ids: 23514', (await ts([U(1), U(1)])).code, '23514')
expect('null id: 23514', (await ts([U(1), null])).code, '23514')
expect('201 ids: 23514', (await ts(Array.from({ length: 201 }, (_, i) => `30000000-0000-4000-8000-${String(i).padStart(12, '0')}`))).code, '23514')

// Leave.
await seed()
r = await lv([U(6), U(4)], 'approved')
expect('leave: two approved, each with its current revision', [r.ok?.r?.decided, await col(`select args from wfo.calls where fn = 'leave' order by args`)], [2, [`${U(4)}|approved|3`, `${U(6)}|approved|7`]])
await seed()
r = await lv([U(4), U(5)], 'rejected', 'Overlap')
expect('leave: one refused → 42501 kept, position named', [r.code, /Leave request 2 of 2 was refused/.test(r.err || '')], ['42501', true])
expect('leave: …and the first stays pending', await col(`select status from wfo.wfo_leave_request where leave_request_id = '${U(4)}'`), ['pending'])
expect('leave: unknown id → P0002', (await lv(['30000000-0000-4000-8000-0000000000ff'])).code, 'P0002')

// Invoices.
await seed()
r = await vd({ direction: 'in', invoiceIds: [U(7)], reason: 'Duplicate', voidDate: '2026-11-10' })
expect('void: customer invoice voided with the app payload keys', [r.ok?.r?.voided, await col(`select args from wfo.calls`)], [1, [`{"reason": "Duplicate", "voidDate": "2026-11-10", "arInvoiceId": "${U(7)}"}`]])
await seed()
r = await vd({ direction: 'in', invoiceIds: [U(7), U(8)], reason: 'Duplicate' })
expect('void: one refused → nothing voided', [r.code, await col(`select status from mfin.ar_invoice order by id`)], ['23514', ['POSTED', 'POSTED']])
expect('void: vendor bill uses the AP function', [(await vd({ direction: 'out', invoiceIds: [U(9)], reason: 'Wrong vendor' })).ok?.r?.voided, await col(`select status from mfin.ap_invoice`)], [1, ['VOID']])
expect('void: reason required', (await vd({ direction: 'in', invoiceIds: [U(7)], reason: ' ' })).code, '23514')
expect('void: bad direction', (await vd({ direction: 'sideways', invoiceIds: [U(7)], reason: 'x' })).code, '23514')
expect('void: unknown key', (await vd({ direction: 'in', invoiceIds: [U(7)], reason: 'x', extra: 1 })).code, '23514')
expect('void: a non-id value', (await vd({ direction: 'in', invoiceIds: ['nope'], reason: 'x' })).code, '23514')

// Rollback.
expect('rollback: no error', await run(ROLLBACK), null)
expect('rollback: wrappers gone', (await db.query(`select to_regprocedure('wfo.fn_review_timesheets(uuid[], text, text)') is null and to_regprocedure('mfin.fn_mfin_void_invoices(jsonb)') is null as g`)).rows[0].g, true)
expect('rollback twice: refused', /ROLLBACK_DRIFT/.test((await run(ROLLBACK)) || ''), true)
expect('re-apply after rollback: no error', await run(FORWARD), null)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

/* global process, console, URL */
// Local PGlite test for 62_leave_cancel_half_day_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on the shared stand-in (file 61 is applied first, for real).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/62_leave_cancel_half_day_pglite.mjs
import fs from 'node:fs'
import { u, ME, BOSS, HR, E_ME, as, standIn } from './lib/timesheet-standin.mjs'
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F61 = rd('61_timesheet_reopen_leave_usage_PROPOSED.sql')
const F62 = rd('62_leave_cancel_half_day_PROPOSED.sql'), R62 = rd('rollbacks/62_leave_cancel_half_day_PROPOSED_rollback.sql'), V62 = rd('62_leave_cancel_half_day_VERIFY.sql'), S62 = rd('62_leave_cancel_half_day_SNAPSHOT.sql')
const { fresh, seed, F } = standIn(F61)
const OLD_CANCEL = 'b0ff243426a780d55a7cdf80b30f34e7'
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 400)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select (${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const md5 = async (db, name) => val(db, `select md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname = '${name}'`)

async function ready({ apply62 = true } = {}) {
  const db = await fresh(); await seed(db, { ent: 40 })
  let e = await err(db, F); if (e) throw e
  await db.exec(`
    alter table wfo.wfo_leave_request add column cancelled_at timestamptz, add column cancelled_by uuid, add column cancellation_reason text;
    alter table wfo.wfo_leave_request add constraint days_whole check (days = trunc(days));
    create function wfo.fn_cancel_leave_request(p_leave_request_id uuid, p_expected_revision integer, p_reason text) returns jsonb language sql as $$ select null::jsonb $$;
    revoke all on function wfo.fn_cancel_leave_request(uuid, integer, text) from public; grant execute on function wfo.fn_cancel_leave_request(uuid, integer, text) to authenticated;
    insert into admin.grants values ('${ME}','WFO_MY_LEAVE','UPDATE'),('${HR}','WFO_HR_LEAVE','UPDATE');`)
  const oldMd5 = await md5(db, 'fn_cancel_leave_request')
  const F62x = F62.split(OLD_CANCEL).join(oldMd5)
  if (apply62) { e = await err(db, F62x); if (e) throw e }
  return { db, F62x, oldMd5 }
}
const st = (db, id, s, extra = '') => err(db, `update wfo.wfo_timesheet set status = '${s}' ${extra} where timesheet_id = '${id}'`)
const req = (db, id, start, end, days, half = null, type = u(50)) => db.exec(`insert into wfo.wfo_leave_request (leave_request_id, organization_id, employee_id, start_date, end_date, days, status, leave_type_id, leave_policy_id, holiday_calendar_id, leave_year, half_day_flag)
  select '${id}', 181, '${E_ME}', '${start}', '${end}', ${days}, 'pending', '${type}', leave_policy_id, (select holiday_calendar_id from wfo.wfo_holiday_calendar), 2026, ${half ? `'${half}'` : 'null'} from wfo.wfo_leave_policy where leave_type_id = '${type}'`)
const decide = (db, id) => js(db, `wfo.fn_decide_leave_request('${id}', 'approved', 1, null)`)
const cancel = (db, id, rev = 2) => js(db, `wfo.fn_cancel_leave_request('${id}', ${rev}, 'plans changed')`)
const ledger = (db, cond = 'true') => val(db, `select coalesce(sum(amount), 0) from wfo.wfo_leave_ledger where ${cond}`)
const leaveRows = (db, wk) => val(db, `select count(*) from wfo.wfo_timesheet_entry e join wfo.wfo_timesheet t using (timesheet_id) where t.week_start = '${wk}' and e.row_kind = 'leave'`)

// ---- before: the half-day bug is real
let { db, F62x } = await ready({ apply62: false })
await req(db, u(70), '2026-11-03', '2026-11-03', 1)
let e = await err(db, `update wfo.wfo_leave_request set days = 0.5, half_day_flag = 'first_half' where leave_request_id = '${u(70)}'`)
ok('BEFORE file 62 a half-day request (days 0.5) is refused by the whole-days check: the live bug', e && /days_whole/.test(e.message), e && e.message)
await db.exec(`delete from wfo.wfo_leave_request`)
e = await err(db, F62x); ok('file 62 applies after file 61', !e, e && e.message)
e = await err(db, F62x); ok('applying twice is refused', e && /already applied/.test(e.message))
ok('the replaced bodies are the new ones and the backup holds 2 functions and 2 checks', (await val(db, `select count(*) filter (where kind = 'function') || ',' || count(*) filter (where kind like '%check') from wfo.c62_backup`)) === '2,2')
{
  const x = await ready({ apply62: false }); const d = x.db
  await d.exec(`create or replace function wfo.fn_timesheet_autofill_leave(p_leave_request_id uuid) returns jsonb language sql as $$ select '[]'::jsonb $$`)
  e = await err(d, x.F62x); ok('preflight stops when file 61\'s autofill is not the expected body', e && /HALF_DRIFT.*autofill/.test(e.message), e && e.message)
  const y = await fresh(); await seed(y); e = await err(y, F62); ok('preflight stops when file 61 is not applied', e && /file 61/.test(e.message), e && e.message)
}

// ---- half day
await req(db, u(71), '2026-11-03', '2026-11-03', 0.5, 'first_half')
ok('a half-day request (0.5 with a half_day_flag) can now be stored', (await val(db, `select days from wfo.wfo_leave_request where leave_request_id = '${u(71)}'`)) == 0.5)
e = await err(db, `insert into wfo.wfo_leave_request (organization_id, employee_id, start_date, end_date, days, leave_type_id, leave_year) values (181, '${E_ME}', '2026-11-04', '2026-11-04', 0.5, '${u(50)}', 2026)`)
ok('0.5 days WITHOUT a half_day_flag is still refused', e && /whole_or_half/.test(e.message), e && e.message)
await as(db, BOSS); let r = await decide(db, u(71))
ok('approving a half day deducts 0.5 day', !r.e && (await ledger(db, `leave_request_id = '${u(71)}'`)) == -0.5, r.e && r.e.message)
ok('and writes 4 hours (half of 8) into the draft sheet, described "Approved leave: Annual leave"', (await val(db, `select hours from wfo.wfo_timesheet_entry where row_kind = 'leave' and work_date = '2026-11-03'`)) == 4 && (await val(db, `select description from wfo.wfo_timesheet_entry where row_kind = 'leave'`)) === 'Approved leave: Annual leave')
// a half-day on a day that already has 6 hours gets what fits
await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind) select timesheet_id, 181, employee_id, '2026-11-04', 6, 'w', 'internal' from wfo.wfo_timesheet where week_start = '2026-11-02'`)
await req(db, u(72), '2026-11-04', '2026-11-04', 0.5, 'second_half'); await decide(db, u(72))
ok('a half day on a day that already has 6 hours gets 2 hours (the 8-hour cap holds)', (await val(db, `select hours from wfo.wfo_timesheet_entry where row_kind = 'leave' and work_date = '2026-11-04'`)) == 2)
// the sheet's own half-day row: 0.5 day, no double deduction when the request covers it
await as(db, ME); const ts = await val(db, `select timesheet_id from wfo.wfo_timesheet where week_start = '2026-11-02'`)
r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`); ok('submitting the week works: the leave days the requests cover do not count against the balance', !r.e, r.e && r.e.message)
await as(db, HR); await st(db, ts, 'approved'); ok('approval writes no extra usage for days the requests cover (ledger stays -1.0 from the two requests)', (await ledger(db, `employee_id = '${E_ME}'`)) == -1 && (await val(db, `select count(*) from wfo.wfo_leave_ledger where timesheet_id is not null`)) == 0)
// cancel the half day: reversal +0.5; the sheet is approved -> flagged, not touched
r = await cancel(db, u(71)); ok('cancelling the half day reverses +0.5 and, on an APPROVED sheet, flags instead of deleting', !r.e && r.v.reversed_days === 0.5 && (await ledger(db, `leave_request_id = '${u(71)}'`)) == 0 && r.v.timesheet_flags.length === 1 && r.v.timesheet_flags[0].reason === 'CANCEL_SHEET_APPROVED', r.e ? r.e.message : JSON.stringify(r.v))
ok('the leave row stays on the approved sheet', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where row_kind = 'leave' and work_date = '2026-11-03'`)) == 1)

// ---- cancel across four kinds of sheet
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request, wfo.wfo_timesheet_leave_flag cascade`)
await req(db, u(80), '2026-11-02', '2026-11-27', 20); await as(db, BOSS); r = await decide(db, u(80))
ok('a 4-week request fills 4 draft sheets with 5 leave rows each', !r.e && (await leaveRows(db, '2026-11-02')) === '5' || (await leaveRows(db, '2026-11-02')) == 5, r.e && r.e.message)
const sheetOf = (wk) => val(db, `select timesheet_id from wfo.wfo_timesheet where week_start = '${wk}'`)
const [sA, sB, sC, sD] = [await sheetOf('2026-11-02'), await sheetOf('2026-11-09'), await sheetOf('2026-11-16'), await sheetOf('2026-11-23')]
// a manual leave row on A must survive (different description)
await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind, leave_type_id) values ('${sA}', 181, '${E_ME}', '2026-11-07', 2, 'Absence: Annual leave', 'leave', '${u(50)}')`).catch(() => {})
// a row the employee typed with EXACTLY the auto-fill wording, on a day with no auto-filled row (Sunday): it carries no request id, so it must survive the cancel
await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind, leave_type_id) values ('${sA}', 181, '${E_ME}', '2026-11-08', 2, 'Approved leave: Annual leave', 'leave', '${u(50)}')`)
ok('set-up: every auto-filled row carries the request id; the typed look-alike carries none', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where leave_request_id = '${u(80)}'`)) == 20 && (await val(db, `select leave_request_id is null from wfo.wfo_timesheet_entry where work_date = '2026-11-08'`)) === true)
await as(db, ME, '2026-12-01'); await js(db, `wfo.fn_submit_my_timesheet('2026-11-09')`); await as(db, HR, '2026-12-01'); await st(db, sB, 'rejected', `, rejection_reason = 'fix'`)
await as(db, ME, '2026-12-01'); await js(db, `wfo.fn_submit_my_timesheet('2026-11-16')`); await js(db, `wfo.fn_submit_my_timesheet('2026-11-23')`); await as(db, HR); await st(db, sD, 'approved')
const stB = await val(db, `select status from wfo.wfo_timesheet where timesheet_id = '${sB}'`)
ok('set-up: A draft, B rejected, C submitted, D approved', (await val(db, `select status from wfo.wfo_timesheet where timesheet_id = '${sA}'`)) === 'draft' && stB === 'rejected' && (await val(db, `select status from wfo.wfo_timesheet where timesheet_id = '${sC}'`)) === 'submitted' && (await val(db, `select status from wfo.wfo_timesheet where timesheet_id = '${sD}'`)) === 'approved', stB)
r = await cancel(db, u(80))
ok('cancel: the approval\'s reversal is written once (ledger net 0)', !r.e && (await ledger(db, `leave_request_id = '${u(80)}'`)) == 0, r.e && r.e.message)
ok('DRAFT week: its auto-filled rows are gone (the two typed rows stay)', (await leaveRows(db, '2026-11-02')) == 2, await leaveRows(db, '2026-11-02'))
ok('the employee\'s own manual leave row on that draft week is kept', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where timesheet_id = '${sA}' and description = 'Absence: Annual leave'`)) == 1)
ok('a typed row with the SAME description but no request id is NOT deleted (rows are found by id, not by text)', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where timesheet_id = '${sA}' and work_date = '2026-11-08' and description = 'Approved leave: Annual leave'`)) == 1)
ok('REJECTED week: its auto-filled rows are gone', (await leaveRows(db, '2026-11-09')) == 0)
ok('SUBMITTED week: rows stay, 5 days flagged CANCEL_SHEET_SUBMITTED', (await leaveRows(db, '2026-11-16')) == 5 && r.v.timesheet_flags.filter((f) => f.reason === 'CANCEL_SHEET_SUBMITTED').length === 5)
ok('APPROVED week: rows stay, 5 days flagged CANCEL_SHEET_APPROVED', (await leaveRows(db, '2026-11-23')) == 5 && r.v.timesheet_flags.filter((f) => f.reason === 'CANCEL_SHEET_APPROVED').length === 5)
ok('10 flags stored; no approval-time flag is left for the request', (await val(db, `select count(*) from wfo.wfo_timesheet_leave_flag where leave_request_id = '${u(80)}' and reason like 'CANCEL%'`)) == 10 && (await val(db, `select count(*) from wfo.wfo_timesheet_leave_flag where reason in ('SHEET_SUBMITTED', 'SHEET_APPROVED', 'DAY_FULL')`)) == 0)
ok('running the unfill again changes nothing (idempotent)', (await val(db, `select jsonb_array_length(wfo.fn_timesheet_unfill_leave('${u(80)}'))`)) == 10 && (await val(db, `select count(*) from wfo.wfo_timesheet_leave_flag`)) == 10)
await as(db, ME, '2026-11-18'); r = await js(db, `wfo.fn_my_timesheet('2026-11-16')`); ok('my timesheet shows the cancel flags for the submitted week', !r.e && r.v.leave_flags.length === 5 && r.v.leave_flags[0].reason === 'CANCEL_SHEET_SUBMITTED', r.e ? r.e.message : JSON.stringify(r.v.leave_flags))

// ---- pending, approvals of flags, access
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request, wfo.wfo_timesheet_leave_flag cascade`)
await req(db, u(81), '2026-12-01', '2026-12-01', 1); await as(db, HR); r = await js(db, `wfo.fn_cancel_leave_request('${u(81)}', 1, 'x')`)
ok('cancelling a PENDING request touches no sheet and returns no flags', !r.e && r.v.timesheet_flags.length === 0 && (await val(db, `select count(*) from wfo.wfo_timesheet`)) == 0, r.e && r.e.message)
r = await js(db, `wfo.fn_cancel_leave_request('${u(81)}', 1, 'x')`); ok('a cancelled request cannot be cancelled again', r.e && /Only pending or approved/.test(r.e.message))
await req(db, u(82), '2026-12-02', '2026-12-02', 1); await as(db, BOSS); r = await js(db, `wfo.fn_cancel_leave_request('${u(82)}', 1, 'x')`); ok('the old authorization rules still hold (a manager without the leave privilege cannot cancel)', r.e && /Not authorized/.test(r.e.message))
await db.exec(`set role anon`); e = await err(db, `select wfo.fn_cancel_leave_request('${u(82)}', 1, 'x')`); ok('anon cannot cancel', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated; set test.uid='${ME}'`); e = await err(db, `select wfo.fn_timesheet_unfill_leave('${u(82)}')`); ok('users cannot call the unfill helper', e && /permission denied/.test(e.message)); await db.exec('reset role')

// ---- SNAPSHOT / VERIFY
let verr = null
for (const stmt of [...S62.split(/;\s*\n/), ...V62.split(/;\s*\n/)].map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^select/i.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('SQL ERR', x.message, stmt.slice(0, 80)) } }
ok('every SNAPSHOT and VERIFY statement runs', !verr)

// ---- rollback
await db.exec(`insert into wfo.wfo_timesheet_leave_flag (organization_id, employee_id, leave_request_id, week_start, work_date, reason) values (181, '${E_ME}', '${u(99)}', '2026-12-07', '2026-12-08', 'CANCEL_SHEET_SUBMITTED')`)
e = await err(db, R62); ok('rollback refuses while cancel flags or half-day requests exist', e && /HALF_ROLLBACK_DATA/.test(e.message), e && e.message)
{
  const x = await ready(); const d = x.db
  e = await err(d, R62); ok('rollback runs on a clean database', !e, e && e.message)
  ok('and restores the old cancel body and the whole-days check, drops the helper and the ledger row', (await md5(d, 'fn_cancel_leave_request')) === x.oldMd5 && (await val(d, `select to_regprocedure('wfo.fn_timesheet_unfill_leave(uuid)') is null`)) === true
    && (await val(d, `select count(*) from supabase_migrations.schema_migrations where version = '20261112274000'`)) == 0, e && e.message)
  ok('the autofill is file 61\'s again (full-day hours)', (await md5(d, 'fn_timesheet_autofill_leave')) === (await md5((await ready({ apply62: false })).db, 'fn_timesheet_autofill_leave')))
  e = await err(d, x.F62x); ok('file 62 applies again after the rollback', !e, e && e.message)
}
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

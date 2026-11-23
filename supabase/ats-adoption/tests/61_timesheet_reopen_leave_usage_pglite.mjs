/* global process, console, URL */
// Local PGlite test for 61_timesheet_reopen_leave_usage_PROPOSED.sql and its rollback, SNAPSHOT and VERIFY, on a STAND-IN of the wfo tables (not the live database).
// The stand-in "old" functions are placeholders (the live bodies are checked by md5 in the real preflight; here the file's md5 constants are swapped for the stand-in ones). The guard is built from the file's own
// new guard text with the two new transitions removed, so the BEFORE/AFTER behaviour of the transition table is exercised.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/61_timesheet_reopen_leave_usage_pglite.mjs
import fs from 'node:fs'
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F0 = rd('61_timesheet_reopen_leave_usage_PROPOSED.sql'), R = rd('rollbacks/61_timesheet_reopen_leave_usage_PROPOSED_rollback.sql'), VER = rd('61_timesheet_reopen_leave_usage_VERIFY.sql'), SNAP = rd('61_timesheet_reopen_leave_usage_SNAPSHOT.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 400)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select (${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }

import { u, ME, BOSS, HR, PAYROLL_ONLY, E_ME, E_HR, as, standIn } from './lib/timesheet-standin.mjs'
const { fresh, seed, OLD, oldMd5, newMd5, F } = standIn(F0)
// ---------------------------------------------------------------------------------------------------------------------------------------------------------
let db = await fresh()
let e = await err(await fresh({ withLeaveRow: true }), F); ok('preflight stops when leave rows already exist on timesheets', e && /leave rows already exist/.test(e.message), e && e.message)
const dd = await fresh(); await dd.exec(`create or replace function wfo.fn_my_timesheet(p_week_start date) returns jsonb language sql as $$ select '{}'::jsonb $$`)
e = await err(dd, F); ok('preflight stops on a drifted body', e && /TS_DRIFT.*fn_my_timesheet/.test(e.message), e && e.message)
await seed(db)
e = await err(db, F); ok('file 61 applies', !e, e && e.message)
if (e) process.exit(1)
ok('the five bodies now carry the new md5s', (await val(db, `select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and md5(prosrc) = any (array['${Object.values(newMd5).join("','")}'])`)) == 5)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
ok('the old definitions were saved for the rollback (5 functions, 1 check)', (await val(db, `select count(*) filter (where kind = 'function') || ',' || count(*) filter (where kind = 'constraint') from wfo.c61_backup`)) === '5,1')

// ---- item 7: guard transitions
const sheet = async (db, emp, wk) => { await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${emp}', '${wk}') on conflict do nothing`); const id = await val(db, `select timesheet_id from wfo.wfo_timesheet where employee_id = '${emp}' and week_start = '${wk}'`)
  await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind) values ('${id}', 181, '${emp}', '${wk}', 4, 'work', 'internal') on conflict do nothing`)
  return id }
await as(db, HR)
let ts = await sheet(db, E_ME, '2026-11-02')
const st = async (id, s, extra = '') => err(db, `update wfo.wfo_timesheet set status = '${s}' ${extra} where timesheet_id = '${id}'`)
ok('draft -> submitted still works', !(await st(ts, 'submitted')))
e = await st(ts, 'draft'); ok('submitted -> draft is now allowed and adds a revision', !e && (await val(db, `select revision_number from wfo.wfo_timesheet where timesheet_id = '${ts}'`)) == 2, e && e.message)
await st(ts, 'submitted'); await st(ts, 'approved')
ok('approved -> draft is allowed; decided_at and the approver are cleared; revision 3', !(await st(ts, 'draft')) && (await val(db, `select revision_number || ',' || (decided_at is null) || ',' || (decided_by_auth_user_id is null) from wfo.wfo_timesheet where timesheet_id = '${ts}'`)) === '3,true,true')
ok('draft -> approved is still refused', (e = await st(ts, 'approved'), e && /Invalid timesheet status change draft -> approved/.test(e.message)), e && e.message)
await st(ts, 'submitted'); await st(ts, 'approved')
e = await st(ts, 'submitted'); ok('approved -> submitted is still refused', e && /approved -> submitted/.test(e.message))
e = await st(ts, 'rejected', `, rejection_reason = 'x'`); ok('approved -> rejected is still refused', e && /approved -> rejected/.test(e.message))
await st(ts, 'draft'); await st(ts, 'submitted'); await st(ts, 'rejected', `, rejection_reason = 'no'`)
ok('rejected -> draft keeps working and keeps the reason', !(await st(ts, 'draft')) && (await val(db, `select rejection_reason from wfo.wfo_timesheet where timesheet_id = '${ts}'`)) === 'no')
await db.exec(`delete from wfo.wfo_timesheet`)

// ---- item 8: window edges
const win = (wk, today) => val(db, `select wfo.fn_timesheet_in_reopen_window(181, '${wk}', '${today}')`)
ok('window: the current Monday and 7 days back are inside', (await win('2026-11-09', '2026-11-11')) === true && (await win('2026-11-02', '2026-11-11')) === true)
ok('window EDGE: 14 days back (10 Nov... 26 Oct) is the last allowed Monday', (await win('2026-10-26', '2026-11-11')) === true && (await win('2026-10-26', '2026-11-15')) === true)
ok('window EDGE: the next Monday back is 21 days (never 15): refused', (await win('2026-10-19', '2026-11-11')) === false && (await win('2026-10-19', '2026-11-15')) === false)
ok('a Sunday "today" still counts from the Monday of its own week', (await win('2026-10-26', '2026-11-15')) === true && (await win('2026-10-26', '2026-11-16')) === false)
// ---- reopen
const wk = '2026-11-02'
const mk = async (who, emp, week, status) => { await as(db, who); const id = await sheet(db, emp, week); if (status !== 'draft') { await st(id, 'submitted'); if (status === 'approved') await st(id, 'approved'); } return id }
ts = await mk(ME, E_ME, wk, 'submitted')
await as(db, ME); let r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('own reopen inside the window: back to draft, revision +1, returns the sheet', !r.e && r.v.timesheet.status === 'draft' && r.v.timesheet.revision_number === 2, r.e && r.e.message)
r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('reopening a draft is refused', r.e && /Only a submitted or approved week/.test(r.e.message))
ts = await val(db, `select timesheet_id from wfo.wfo_timesheet where week_start = '${wk}'`); await st(ts, 'submitted')
await as(db, ME, '2026-11-30'); r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('own reopen outside the window: "Ask HR to reopen this week."', r.e && r.e.message === 'Ask HR to reopen this week.' && r.e.code === '55000', r.e && r.e.message)
await as(db, HR, '2026-11-30'); r = await js(db, `wfo.fn_hr_reopen_timesheet('${ts}')`); ok('HR reopens outside the window', !r.e && r.v.status === 'draft', r.e && r.e.message)
await st(ts, 'submitted'); await as(db, PAYROLL_ONLY); r = await js(db, `wfo.fn_hr_reopen_timesheet('${ts}')`); ok('a user without APPROVE on the HR timesheet interface cannot use the HR reopen', r.e && /Not authorized/.test(r.e.message))
await as(db, ME); r = await js(db, `wfo.fn_hr_reopen_timesheet('${ts}')`); ok('an ordinary employee cannot either', r.e && /Not authorized/.test(r.e.message))
const hrSheet = await mk(HR, E_HR, wk, 'submitted'); await as(db, HR, '2026-11-30'); r = await js(db, `wfo.fn_hr_reopen_timesheet('${hrSheet}')`); ok('HR cannot reopen their OWN sheet', r.e && /your own timesheet/.test(r.e.message), r.e && r.e.message)
r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('and the own-sheet function refuses HR outside the window too', r.e && /Ask HR/.test(r.e.message))
await db.exec(`insert into wfo.wfo_payroll_run (organization_id, period_start, period_end, status, approved_at) values (181, '2026-11-01', '2026-11-30', 'processed', now())`)
await as(db, ME); r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('an approved payroll run covering the week blocks the owner', r.e && /payroll period that has already been approved/.test(r.e.message), r.e && r.e.message)
await as(db, HR, '2026-11-30'); r = await js(db, `wfo.fn_hr_reopen_timesheet('${ts}')`); ok('...and HR', r.e && /payroll period/.test(r.e.message))
await db.exec(`update wfo.wfo_payroll_run set status = 'draft', approved_at = null`); await as(db, ME); r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('a DRAFT run does not block', !r.e, r.e && r.e.message)
await db.exec(`update wfo.wfo_payroll_run set status = 'cancelled', approved_at = now()`); await st(ts, 'submitted'); r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('a CANCELLED run does not block', !r.e, r.e && r.e.message)
await db.exec(`update wfo.wfo_payroll_run set status = 'paid', approved_at = null, period_start = '2026-12-01', period_end = '2026-12-31'`); await st(ts, 'submitted'); r = await js(db, `wfo.fn_reopen_my_timesheet('${wk}')`); ok('a run in another period does not block', !r.e, r.e && r.e.message)
await db.exec(`delete from wfo.wfo_payroll_run; delete from wfo.wfo_timesheet`)

// ---- items 11, 12, 8 (reversal): leave on the sheet
const leaveRow = (id, emp, day, hrs, type) => db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind, leave_type_id) values ('${id}', 181, '${emp}', '${day}', ${hrs}, 'Absence', 'leave', '${type}')`)
const ledger = (cond = 'true') => val(db, `select coalesce(sum(amount), 0) from wfo.wfo_leave_ledger where ${cond}`)
await as(db, ME)
ts = await sheet(db, E_ME, '2026-11-02'); await leaveRow(ts, E_ME, '2026-11-03', 8, u(50))
await db.exec(`delete from wfo.wfo_timesheet_entry where timesheet_id = '${ts}' and row_kind <> 'leave'`).catch(() => {})
r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`); ok('submit with 1 leave day and an EMPTY ledger works (the policy entitlement of 10 days is the balance)', !r.e && r.v.timesheet.status === 'submitted', r.e && r.e.message)
await as(db, HR); ok('approval writes ONE USAGE of -1 day tagged to the sheet and the day', !(await st(ts, 'approved')) && (await ledger(`timesheet_id = '${ts}' and entry_type = 'USAGE' and usage_date = '2026-11-03' and leave_year = 2026`)) == -1 && (await val(db, `select count(*) from wfo.wfo_leave_ledger where timesheet_id = '${ts}'`)) == 1)
ok('the available balance seen by a request is now 9', (await val(db, `select (wfo.fn_leave_resolve_request(181, '${E_ME}', '${u(50)}', '2026-11-10', '2026-11-10', null, false)).o_available`)) == 9)
await as(db, ME); r = await js(db, `wfo.fn_reopen_my_timesheet('2026-11-02')`); ok('reopening the approved sheet writes the USAGE_REVERSAL (+1) once; net 0', !r.e && (await ledger(`timesheet_id = '${ts}'`)) == 0 && (await val(db, `select count(*) from wfo.wfo_leave_ledger where entry_type = 'USAGE_REVERSAL' and reverses_ledger_entry_id is not null`)) == 1, r.e && r.e.message)
await st(ts, 'submitted'); await as(db, HR); await st(ts, 'approved')
ok('approving again writes a NEW usage (net -1)', (await ledger(`timesheet_id = '${ts}'`)) == -1 && (await val(db, `select count(*) from wfo.wfo_leave_ledger where entry_type = 'USAGE' and timesheet_id = '${ts}'`)) == 2)
await as(db, ME); await js(db, `wfo.fn_reopen_my_timesheet('2026-11-02')`)
ok('the second reopen reverses only the new usage (2 usages, 2 reversals, net 0)', (await val(db, `select count(*) from wfo.wfo_leave_ledger where entry_type = 'USAGE_REVERSAL'`)) == 2 && (await ledger(`timesheet_id = '${ts}'`)) == 0)
e = await err(db, `insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, timesheet_id, usage_date, reverses_ledger_entry_id) select organization_id, employee_id, leave_type_id, leave_year, 'USAGE_REVERSAL', 1, timesheet_id, usage_date, reverses_ledger_entry_id from wfo.wfo_leave_ledger where entry_type = 'USAGE_REVERSAL' limit 1`)
ok('a second reversal of the same usage is refused by the unique index (idempotent)', e && /unique|duplicate/i.test(e.message), e && e.message)
e = await err(db, `insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount) values (181, '${E_ME}', '${u(50)}', 2026, 'USAGE', -1)`); ok('a USAGE with neither a request nor a sheet is still refused', e && /usage_source/.test(e.message), e && e.message)
await st(ts, 'submitted'); await as(db, HR); await st(ts, 'approved'); await db.exec(`update wfo.wfo_timesheet set note = note where timesheet_id = '${ts}'`).catch(() => {})
ok('a no-op update on an approved sheet writes nothing more', (await val(db, `select count(*) from wfo.wfo_leave_ledger where entry_type = 'USAGE'`)) == 3)
await db.exec(`delete from wfo.wfo_leave_ledger; delete from wfo.wfo_timesheet_entry; delete from wfo.wfo_timesheet`).catch(() => {})

// no double deduction: an approved request already covers the day
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet cascade`).catch(() => {})
await db.exec(`insert into wfo.wfo_leave_request (leave_request_id, organization_id, employee_id, start_date, end_date, days, status, leave_type_id, leave_policy_id, holiday_calendar_id, leave_year) select '${u(70)}', 181, '${E_ME}', '2026-11-03', '2026-11-03', 1, 'approved', '${u(50)}', leave_policy_id, (select holiday_calendar_id from wfo.wfo_holiday_calendar), 2026 from wfo.wfo_leave_policy where leave_type_id = '${u(50)}'`)
await db.exec(`insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, leave_request_id) values (181, '${E_ME}', '${u(50)}', 2026, 'USAGE', -1, '${u(70)}')`)
await as(db, ME); ts = await sheet(db, E_ME, '2026-11-02'); await leaveRow(ts, E_ME, '2026-11-03', 8, u(50)); await leaveRow(ts, E_ME, '2026-11-04', 8, u(50))
r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`); ok('a day an approved request covers is not counted against the balance at submit', !r.e, r.e && r.e.message)
await as(db, HR); await st(ts, 'approved')
ok('NO DOUBLE DEDUCTION: approval writes a USAGE only for the uncovered day (4 Nov); the covered day (3 Nov) is skipped', (await val(db, `select string_agg(usage_date::text, ',') from wfo.wfo_leave_ledger where timesheet_id = '${ts}' and entry_type = 'USAGE'`)) === '2026-11-04' && (await ledger(`employee_id = '${E_ME}'`)) == -2)

// balance error and allow_negative
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request cascade`).catch(() => {})
await db.exec(`insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, reason) values (181, '${E_ME}', '${u(51)}', 2026, 'OPENING', 1.5, 'opening'), (181, '${E_ME}', '${u(51)}', 2026, 'ENTITLEMENT', 0.5, null)`).catch(() => {})
await as(db, ME); ts = await sheet(db, E_ME, '2026-11-02')
for (const d of ['2026-11-03', '2026-11-04', '2026-11-05']) await leaveRow(ts, E_ME, d, 8, u(51))
r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`)
ok('BALANCE ERROR: the exact sentence, with Available and Used', r.e && r.e.message === "You don't have enough Sick leave for this week. Available: 2 days. This sheet uses 3 days. Request leave and get it approved first, then submit." && r.e.code === '23514', r.e && r.e.message)
ok('the sheet stayed a draft', (await val(db, `select status from wfo.wfo_timesheet where timesheet_id = '${ts}'`)) === 'draft')
await db.exec(`update wfo.wfo_leave_policy set allow_negative = true where leave_type_id = '${u(51)}'`)
r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`); ok('ALLOW_NEGATIVE: the same sheet submits', !r.e && r.v.timesheet.status === 'submitted', r.e && r.e.message)
await db.exec(`update wfo.wfo_leave_policy set allow_negative = false where leave_type_id = '${u(51)}'`)
await as(db, HR); await st(ts, 'approved'); ok('and approval then drives the balance below zero (-3 days used)', (await ledger(`timesheet_id = '${ts}'`)) == -3)
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet cascade`).catch(() => {})
await as(db, ME); ts = await sheet(db, E_ME, '2026-11-02'); await leaveRow(ts, E_ME, '2026-11-07', 8, u(50)); await leaveRow(ts, E_ME, '2026-11-03', 4, u(50)); await leaveRow(ts, E_ME, '2026-11-04', 4, u(50))
r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`); ok('a weekend leave row takes nothing from the balance; two half days count 0.5 each', !r.e, r.e && r.e.message)
await as(db, HR); await st(ts, 'approved'); ok('approval: Saturday skipped, two half-day USAGEs (-0.5 each)', (await val(db, `select count(*) from wfo.wfo_leave_ledger where timesheet_id = '${ts}'`)) == 2 && (await ledger(`timesheet_id = '${ts}'`)) == -1)
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet cascade`).catch(() => {})
await db.exec(`delete from wfo.wfo_leave_policy where leave_type_id = '${u(51)}'`)
await as(db, ME); ts = await sheet(db, E_ME, '2026-11-02'); await leaveRow(ts, E_ME, '2026-11-03', 8, u(51)); r = await js(db, `wfo.fn_submit_my_timesheet('2026-11-02')`)
ok('a leave type with no policy for the day blocks the submit with a clear sentence', r.e && /You can't use Sick leave/.test(r.e.message) && /No leave policy/.test(r.e.message), r.e && r.e.message)
await db.exec(`insert into wfo.wfo_leave_policy (organization_id, leave_type_id, effective_from, annual_entitlement) values (181, '${u(51)}', '2026-01-01', 5)`)

// ---- saving rows
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet cascade`).catch(() => {})
await as(db, ME); await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${E_ME}', '2026-11-02')`); ts = await val(db, `select timesheet_id from wfo.wfo_timesheet`)
r = await js(db, `wfo.fn_replace_timesheet_entries('${ts}', '[{"row_kind":"leave","work_date":"2026-11-03","hours":8,"description":"Absence"}]'::jsonb)`); ok('a leave row without a leave type is refused', r.e && /Choose the leave type/.test(r.e.message), r.e && r.e.message)
r = await js(db, `wfo.fn_replace_timesheet_entries('${ts}', '[{"row_kind":"leave","leave_type_id":"${u(50)}","work_date":"2026-11-03","hours":8,"description":"Absence"},{"row_kind":"internal","leave_type_id":"${u(50)}","work_date":"2026-11-04","hours":2,"description":"x"}]'::jsonb)`)
ok('a leave row with a type is saved; a leave type on a non-leave row is dropped', !r.e && r.v == 10 && (await val(db, `select count(*) from wfo.wfo_timesheet_entry where leave_type_id is not null`)) == 1, r.e && r.e.message)
await db.exec(`insert into wfo.wfo_leave_type (leave_type_id, organization_id, leave_type_code, leave_type_name, is_active) values ('${u(52)}', 181, 'OFF', 'Off', false)`)
r = await js(db, `wfo.fn_replace_timesheet_entries('${ts}', '[{"row_kind":"leave","leave_type_id":"${u(52)}","work_date":"2026-11-03","hours":8,"description":"Absence"}]'::jsonb)`); ok('an inactive leave type is refused', r.e && /Choose the leave type/.test(r.e.message))
e = await err(db, `insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind) values ('${ts}', 181, '${E_ME}', '2026-11-05', 1, 'x', 'leave')`); ok('the table itself refuses a leave row without a type', e && /leave_type_chk/.test(e.message))

// ---- item 9: fn_my_timesheet
await db.exec(`truncate wfo.wfo_timesheet_entry, wfo.wfo_timesheet cascade`).catch(() => {})
await as(db, ME); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`)
ok('a week with no sheet: timesheet null, EMPTY available_projects, INTERNAL still offered, leave types listed with balances, nothing flagged', !r.e && r.v.timesheet === null && r.v.available_projects.length === 0 && r.v.assigned_projects.length === 1 && r.v.assigned_projects[0].project_code === 'INTERNAL' && r.v.leave_types.length === 2 && r.v.approved_leave.length === 0 && r.v.leave_flags.length === 0, r.e && r.e.message)
ok('leave types: Annual 10, Sick 5 (balance via fn_leave_resolve_request), sorted by name', r.v.leave_types[0].leave_type_name === 'Annual leave' && r.v.leave_types[0].available == 10 && r.v.leave_types[1].available == 5 && r.v.leave_types[0].allow_negative === false)
await db.exec(`update wfo.wfo_leave_type set is_active = false where organization_id = 181`); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`); ok('NO leave types: an empty list (the "Ask HR" state)', r.v.leave_types.length === 0)
await db.exec(`update wfo.wfo_leave_type set is_active = true where leave_type_id in ('${u(50)}', '${u(51)}')`)
await db.exec(`insert into mfin.customer values ('${u(80)}', 'Acme'); insert into mfin.project (id, organization_id, project_code, project_name, billing_type_code, customer_id) values ('${u(81)}', 181, 'P1', 'Alpha', 'TM', '${u(80)}'), ('${u(82)}', 181, 'P2', 'Beta', null, null), ('${u(83)}', 181, 'P3', 'Gamma', 'TM', null);
  insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, start_date) values (181, '${E_ME}', '${u(81)}', '2026-01-01'), (181, '${E_ME}', '${u(82)}', '2026-01-01'), (181, '${E_ME}', '${u(83)}', '2025-01-01');
  update wfo.wfo_employee_project set status = 'cancelled' where project_id = '${u(83)}'`)
await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${E_ME}', '2026-11-09')`); ts = await val(db, `select timesheet_id from wfo.wfo_timesheet`)
await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, project_id, work_date, hours, description, row_kind) values ('${ts}', 181, '${E_ME}', '${u(81)}', '2026-11-09', 4, 'x', 'project')`)
r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`); ok('available_projects: only ACTIVE assignments not already on the sheet (P1 is on it, P3 is cancelled): just P2', r.v.available_projects.length === 1 && r.v.available_projects[0].project_code === 'P2' && r.v.assigned_projects.length === 3, JSON.stringify(r.v.available_projects))
ok('a draft: can_resubmit false, no locked reason, editable', r.v.timesheet.can_resubmit === false && r.v.timesheet.locked_reason === null && r.v.timesheet.editable === true && r.v.timesheet.revision_number === 1)
await db.exec(`update wfo.wfo_timesheet set status = 'submitted' where timesheet_id = '${ts}'`); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`); ok('submitted inside the window: can_resubmit true', r.v.timesheet.can_resubmit === true && r.v.timesheet.locked_reason === null)
await as(db, ME, '2026-12-14'); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`); ok('submitted outside the window: can_resubmit false, locked_reason OUTSIDE_WINDOW', r.v.timesheet.can_resubmit === false && r.v.timesheet.locked_reason === 'OUTSIDE_WINDOW')
await db.exec(`insert into wfo.wfo_payroll_run (organization_id, period_start, period_end, status) values (181, '2026-11-01', '2026-11-30', 'processed')`); await as(db, ME); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`)
ok('a week in an approved payroll period: locked_reason PAY_PERIOD_APPROVED (wins over the window)', r.v.timesheet.can_resubmit === false && r.v.timesheet.locked_reason === 'PAY_PERIOD_APPROVED')
await db.exec(`delete from wfo.wfo_payroll_run`)
await db.exec(`insert into wfo.wfo_leave_request (leave_request_id, organization_id, employee_id, start_date, end_date, days, status, leave_type_id, leave_policy_id, holiday_calendar_id, leave_year) select '${u(71)}', 181, '${E_ME}', '2026-11-12', '2026-11-16', 3, 'approved', '${u(50)}', leave_policy_id, (select holiday_calendar_id from wfo.wfo_holiday_calendar), 2026 from wfo.wfo_leave_policy where leave_type_id = '${u(50)}'`)
r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`); ok('approved_leave lists the WORKING days of the week that a request covers (12 and 13 Nov; 16 Nov belongs to the next week and the weekend is not listed)', r.v.approved_leave.map((x) => x.work_date).join() === '2026-11-12,2026-11-13' && r.v.approved_leave[0].leave_type_name === 'Annual leave', JSON.stringify(r.v.approved_leave))
await db.exec(`insert into wfo.wfo_holiday (organization_id, holiday_calendar_id, holiday_date, holiday_name) select 181, holiday_calendar_id, '2026-11-13', 'Fest' from wfo.wfo_holiday_calendar`); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`)
ok('a holiday inside the request is not listed', r.v.approved_leave.map((x) => x.work_date).join() === '2026-11-12')
await db.exec(`delete from wfo.wfo_holiday; delete from wfo.wfo_leave_request`)
await as(db, PAYROLL_ONLY); r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`); ok('a user with no employee record gets the old error', r.e && /No employee record/.test(r.e.message))

// ---- item 10: auto-fill on approval of a request
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request cascade`).catch(() => {})
const req = async (id, start, end, days, type = u(50)) => db.exec(`insert into wfo.wfo_leave_request (leave_request_id, organization_id, employee_id, start_date, end_date, days, status, leave_type_id, leave_policy_id, holiday_calendar_id, leave_year) select '${id}', 181, '${E_ME}', '${start}', '${end}', ${days}, 'pending', '${type}', leave_policy_id, (select holiday_calendar_id from wfo.wfo_holiday_calendar), 2026 from wfo.wfo_leave_policy where leave_type_id = '${type}'`)
const decide = (id) => js(db, `wfo.fn_decide_leave_request('${id}', 'approved', 1, null)`)
await req(u(72), '2026-11-16', '2026-11-20', 5)
await as(db, BOSS); r = await decide(u(72)); ok('approving a request with NO timesheet creates the draft sheet and 5 leave rows of 8 hours', !r.e && r.v.status === 'approved' && r.v.timesheet_flags.length === 0 && (await val(db, `select count(*) from wfo.wfo_timesheet where week_start = '2026-11-16' and status = 'draft'`)) == 1 && (await val(db, `select count(*) || ',' || sum(hours) from wfo.wfo_timesheet_entry where row_kind = 'leave'`)) === '5,40', r.e && r.e.message)
ok('the rows are described "Approved leave: <type>", unbilled, with the type', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where description = 'Approved leave: Annual leave' and not is_billable and leave_type_id = '${u(50)}' and project_id is null`)) == 5)
ok('the request deduction was written once (the ledger sees -5) and the autofill added NO usage', (await ledger(`leave_request_id = '${u(72)}'`)) == -5 && (await val(db, `select count(*) from wfo.wfo_leave_ledger where timesheet_id is not null`)) == 0)
ok('re-running the autofill adds nothing (idempotent)', (await val(db, `select jsonb_array_length(wfo.fn_timesheet_autofill_leave('${u(72)}'))`)) == 0 && (await val(db, `select count(*) from wfo.wfo_timesheet_entry where row_kind = 'leave'`)) == 5)

ok('every auto-filled row stores the request it came from (leave_request_id), and a request id on any other row kind is refused', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where row_kind = 'leave' and leave_request_id = '${u(72)}'`)) == 5 && !!(await err(db, `update wfo.wfo_timesheet_entry set row_kind = 'internal', leave_type_id = null where row_kind = 'leave' and work_date = '2026-11-16'`)))
{ // saving the week again (the employee edits a note) re-links each leave row to the approved request that covers its day, server side; a client-sent leave_request_id is ignored
  await as(db, ME, '2026-11-20'); const tsx = await val(db, `select timesheet_id from wfo.wfo_timesheet where week_start = '2026-11-16'`)
  r = await js(db, `wfo.fn_replace_timesheet_entries('${tsx}', '[{"row_kind":"leave","leave_type_id":"${u(50)}","work_date":"2026-11-16","hours":8,"description":"Approved leave: Annual leave","leave_request_id":"${u(1)}"}]'::jsonb)`)
  ok('a re-saved leave row is linked to the covering approved request, not to what the client sent', !r.e && (await val(db, `select leave_request_id from wfo.wfo_timesheet_entry where row_kind = 'leave'`)) === u(72), r.e && r.e.message)
  r = await js(db, `wfo.fn_replace_timesheet_entries('${tsx}', '[{"row_kind":"leave","leave_type_id":"${u(50)}","work_date":"2026-11-21","hours":4,"description":"Absence"}]'::jsonb)`)
  ok('a leave row on a day no approved request covers carries no request id', !r.e && (await val(db, `select leave_request_id is null from wfo.wfo_timesheet_entry where row_kind = 'leave'`)) === true, r.e && r.e.message)
  await as(db, BOSS)
}
// partially full day, a full day, two weeks, a weekend
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request cascade`)
await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${E_ME}', '2026-11-23')`); ts = await val(db, `select timesheet_id from wfo.wfo_timesheet`)
await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind) values ('${ts}', 181, '${E_ME}', '2026-11-24', 6, 'w', 'internal'), ('${ts}', 181, '${E_ME}', '2026-11-25', 8, 'w', 'internal')`)
await req(u(73), '2026-11-24', '2026-12-02', 7); await as(db, BOSS); r = await decide(u(73))
ok('a day with 6 hours already gets 2 leave hours (the daily limit of 8 holds)', (await val(db, `select hours from wfo.wfo_timesheet_entry where row_kind = 'leave' and work_date = '2026-11-24'`)) == 2, r.e && r.e.message)
ok('a FULL day (8 hours) gets no leave row and is flagged DAY_FULL', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where row_kind = 'leave' and work_date = '2026-11-25'`)) == 0 && r.v.timesheet_flags.some((f) => f.reason === 'DAY_FULL' && f.work_date === '2026-11-25'), JSON.stringify(r.v))
ok('the request spans two weeks: the second week gets its own draft sheet with the working days (30 Nov to 2 Dec)', (await val(db, `select count(*) from wfo.wfo_timesheet_entry e join wfo.wfo_timesheet t using (timesheet_id) where t.week_start = '2026-11-30' and e.row_kind = 'leave'`)) == 3)
ok('the weekend (28 and 29 Nov) got no rows', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where work_date in ('2026-11-28', '2026-11-29')`)) == 0)
ok('no daily total exceeds 8 hours', (await val(db, `select max(h) from (select work_date, sum(hours) h from wfo.wfo_timesheet_entry group by 1) x`)) <= 8)
// submitted and approved weeks
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request, wfo.wfo_timesheet_leave_flag cascade`)
await as(db, ME); const s1 = await sheet(db, E_ME, '2026-12-07'); await st(s1, 'submitted'); const s2 = await sheet(db, E_ME, '2026-12-14'); await st(s2, 'submitted'); await as(db, HR); await st(s2, 'approved')
await req(u(74), '2026-12-07', '2026-12-18', 10); await as(db, BOSS); r = await decide(u(74))
ok('SUBMITTED week: nothing written, flagged SHEET_SUBMITTED (5 days)', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where timesheet_id = '${s1}' and row_kind = 'leave'`)) == 0 && r.v.timesheet_flags.filter((f) => f.reason === 'SHEET_SUBMITTED').length === 5, JSON.stringify(r.v))
ok('APPROVED week: nothing written, flagged SHEET_APPROVED (5 days)', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where timesheet_id = '${s2}' and row_kind = 'leave'`)) == 0 && r.v.timesheet_flags.filter((f) => f.reason === 'SHEET_APPROVED').length === 5)
ok('the flags are stored once (10 rows) and a second run does not duplicate them', (await val(db, `select count(*) from wfo.wfo_timesheet_leave_flag`)) == 10 && (await val(db, `select jsonb_array_length(wfo.fn_timesheet_autofill_leave('${u(74)}'))`)) == 10 && (await val(db, `select count(*) from wfo.wfo_timesheet_leave_flag`)) == 10)
await as(db, ME, '2026-12-08'); r = await js(db, `wfo.fn_my_timesheet('2026-12-07')`); ok('my timesheet shows the flags for a submitted week (5 days with no leave row)', r.v.leave_flags.length === 5 && r.v.leave_flags[0].reason === 'SHEET_SUBMITTED', JSON.stringify(r.v.leave_flags))
await js(db, `wfo.fn_reopen_my_timesheet('2026-12-07')`); r = await js(db, `wfo.fn_my_timesheet('2026-12-07')`); ok('after reopening, the flags remain until the employee adds the leave rows', r.v.leave_flags.length === 5)
// rejected week is writable
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request cascade`)
await as(db, ME); const s3 = await sheet(db, E_ME, '2026-12-21'); await st(s3, 'submitted'); await as(db, HR); await st(s3, 'rejected', `, rejection_reason = 'fix'`)
await req(u(75), '2026-12-22', '2026-12-22', 1); await as(db, BOSS); r = await decide(u(75)); ok('a REJECTED week (the employee can edit it) receives the row (a guess, see the header)', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where timesheet_id = '${s3}' and row_kind = 'leave'`)) == 1, JSON.stringify(r.e || r.v))
// own request cannot be decided
await db.exec(`truncate wfo.wfo_leave_ledger, wfo.wfo_timesheet_entry, wfo.wfo_timesheet, wfo.wfo_leave_request cascade`); await req(u(76), '2026-12-22', '2026-12-22', 1); await as(db, ME); r = await decide(u(76)); ok('the old rules still apply: an employee cannot decide their own request', r.e && /cannot decide your own/.test(r.e.message))
// guard: direct entry insert into approved sheet still locked
await as(db, ME); ts = await sheet(db, E_ME, '2027-01-04'); await st(ts, 'submitted'); e = await err(db, `insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind) values ('${ts}', 181, '${E_ME}', '2027-01-05', 1, 'x', 'internal')`); ok('the entry guard still locks a submitted sheet', e && /locked/.test(e.message))
// access
await db.exec(`set role anon`); e = await err(db, `select wfo.fn_reopen_my_timesheet('2026-11-02')`); ok('anon cannot run the reopen functions', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated; set test.uid='${ME}'`); e = await err(db, `select wfo.fn_timesheet_autofill_leave('${u(76)}')`); ok('users cannot call the autofill or the shortfall helper directly', e && /permission denied/.test(e.message)); e = await err(db, `select * from wfo.wfo_timesheet_leave_flag`); ok('nobody can read the flag table directly', e && /permission denied/.test(e.message)); await db.exec('reset role')
// SNAPSHOT / VERIFY
let verr = null
for (const stmt of [...SNAP.split(/;\s*\n/), ...VER.split(/;\s*\n/)].map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^select/i.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('SQL ERR', x.message, stmt.slice(0, 80)) } }
ok('every SNAPSHOT and VERIFY statement runs', !verr)
// rollback
e = await err(db, R.split(OLD.guard).join(oldMd5.guard)); ok('rollback refuses while timesheet ledger rows or leave entries exist', e && /TS_ROLLBACK_DATA/.test(e.message), e && e.message)
const d2 = await fresh(); await seed(d2); await err(d2, F)
const R2 = R
e = await err(d2, R2); ok('rollback runs on a clean database', !e, e && e.message)
ok('and restores the five old bodies (their stand-in md5s), drops the new objects and the ledger row', (await val(d2, `select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and md5(prosrc) = any (array['${Object.values(oldMd5).join("','")}'])`)) == 5 && (await val(d2, `select to_regprocedure('wfo.fn_reopen_my_timesheet(date)') is null`)) === true
  && (await val(d2, `select count(*) from supabase_migrations.schema_migrations where version = '20261112272000'`)) == 0 && (await val(d2, `select count(*) from information_schema.columns where table_name = 'wfo_leave_ledger' and column_name = 'timesheet_id'`)) == 0, e && e.message)
ok('the old ledger check is back (a USAGE with a request only)', (await err(d2, `insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount) values (181, '${E_ME}', '${u(50)}', 2026, 'USAGE', -1)`)) !== null)
e = await err(d2, F); ok('file 61 applies again after the rollback', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

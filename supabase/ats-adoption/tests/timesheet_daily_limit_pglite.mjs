/* global process, console, URL */
// Local PGlite test for 20261106130000_wfo_timesheet_daily_limit_PROPOSED.sql (and its rollback). NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/timesheet_daily_limit_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD = fs.readFileSync(A + '20261106130000_wfo_timesheet_daily_limit_PROPOSED.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/20261106130000_wfo_timesheet_daily_limit_PROPOSED_rollback.sql', 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const db = new PGlite()
const refusal = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return String(e.message) } }
const E = "'00000000-0000-0000-0000-000000000001'"

await db.exec(`
create role authenticated; create role anon; create schema wfo;
create table wfo.wfo_timesheet_entry (entry_id serial primary key, timesheet_id int, organization_id bigint, employee_id uuid, work_date date, hours numeric, row_kind text);
insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours) values (9, 221, ${E}, '2026-10-01', 10);  -- an old day already over 8
`)
await db.exec(FORWARD)
expect('trigger installed', (await db.query(`select count(*)::int n from pg_trigger where tgname = 'trg_wfo_timesheet_daily_limit'`)).rows[0].n, 1)
expect('second run refused by name', (await refusal(FORWARD))?.includes('TIMESHEET_LIMIT_ALREADY_APPLIED'), true)

expect('8 hours across two rows is allowed', await refusal(`begin; insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours) values (1,221,${E},'2026-10-12',5),(1,221,${E},'2026-10-12',3); commit;`), null)
expect('a third row taking the day to 9 is refused at commit', (await refusal(`begin; insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours) values (1,221,${E},'2026-10-12',1); commit;`))?.includes('at most 8 hours'), true)
expect('the save pattern (delete the week, re-insert) is judged on the final total', await refusal(`begin; delete from wfo.wfo_timesheet_entry where timesheet_id = 1; insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours) values (1,221,${E},'2026-10-12',6),(1,221,${E},'2026-10-12',2); commit;`), null)
expect('raising one row over the limit is refused', (await refusal(`begin; update wfo.wfo_timesheet_entry set hours = 7 where timesheet_id = 1 and hours = 6; commit;`))?.includes('at most 8 hours'), true)
expect('another person on the same day is separate', await refusal(`begin; insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours) values (2,221,'00000000-0000-0000-0000-000000000002','2026-10-12',8); commit;`), null)
expect('deleting rows on an old over-limit day is never blocked', await refusal(`begin; delete from wfo.wfo_timesheet_entry where work_date = '2026-10-01'; commit;`), null)

await db.exec(ROLLBACK)
expect('rollback removes the trigger', (await db.query(`select count(*)::int n from pg_trigger where tgname = 'trg_wfo_timesheet_daily_limit'`)).rows[0].n, 0)
console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

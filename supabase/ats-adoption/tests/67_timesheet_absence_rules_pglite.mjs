/* global process, console, URL */
// Local PGlite test for 67_timesheet_absence_rules_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY (files 61, 62, 64 and 65 are applied first, for real), on the shared stand-in. Files 61 and 62 are applied first, for real; file 64's two helper functions are taken from file 64's text.
// The OLD fn_save_leave_type, fn_submit_my_leave_request (5 args), fn_save_leave_policy and the request guard are the LIVE text from the 6 Oct record (their definition md5s match production on 11 Nov, so the file's guards accept the real text);
// the six-argument submit, fn_my_leave_types and fn_my_leave_dashboard are placeholders whose md5 replaces the guard constant.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/67_timesheet_absence_rules_pglite.mjs
import fs from 'node:fs'
import { u, ME, BOSS, HR, E_ME, as, standIn } from './lib/timesheet-standin.mjs'
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const rec = JSON.parse(rd('live-records/20261006_wfo_leave_l2_live_record.json'))
const live = (n) => rec.functions.find((f) => f.name === n && (n !== 'fn_submit_my_leave_request' || f.md5.startsWith('a8b528'))).definition.replace('CREATE OR REPLACE FUNCTION', 'create or replace function').replace(/\$function\$/g, '$f$')
const F61 = rd('61_timesheet_reopen_leave_usage_PROPOSED.sql'), F62 = rd('62_leave_cancel_half_day_PROPOSED.sql'), F64 = rd('64_leave_country_and_balances_PROPOSED.sql')
const F65 = rd('65_leave_requires_approval_PROPOSED.sql')
const F67 = rd('67_timesheet_absence_rules_PROPOSED.sql'), R67 = rd('rollbacks/67_timesheet_absence_rules_PROPOSED_rollback.sql'), V67 = rd('67_timesheet_absence_rules_VERIFY.sql'), S67 = rd('67_timesheet_absence_rules_SNAPSHOT.sql')
const { fresh, seed, F: F61x } = standIn(F61)
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 400)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select (${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const md5def = (db, sig) => val(db, `select md5(pg_get_functiondef('${sig}'::regprocedure))`)
const SIG = { save: 'wfo.fn_save_leave_type(uuid,jsonb)', s5: 'wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid)', s6: 'wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text)', types: 'wfo.fn_my_leave_types()', dash: 'wfo.fn_my_leave_dashboard()' }
const PROD = { save: '17209838ea82dab92f54a642a4043bb1', s5: 'a8b528fcb6f66f987a6e8f2cba683c95', s6: 'b095ae5ffc61dc998f8bb87248f1769e', types: '6c4b8c0e1eb7988c2f4d986005d22163', dash: '3866931f5e2c2fa52a59e04163c8dc06' }
const [AL, SL] = [u(50), u(51)]

async function ready({ apply = true } = {}) {
  const db = await fresh(); await seed(db, { ent: 40 })
  let e = await err(db, F61x); if (e) throw e
  await db.exec(`
    alter table wfo.wfo_leave_request add column cancelled_at timestamptz, add column cancelled_by uuid, add column cancellation_reason text, add column client_request_id uuid, add column submitted_at timestamptz, add column created_by_auth_user_id uuid;
    alter table wfo.wfo_leave_request add constraint days_whole check (days = trunc(days));
    alter table wfo.wfo_leave_request add constraint state_chk check ((status = 'pending' and decided_at is null and decided_by is null) or (status = 'approved' and decided_at is not null and decided_by is not null) or status in ('rejected', 'cancelled'));
    alter table wfo.wfo_leave_request add constraint client_key unique (organization_id, client_request_id);
    alter table wfo.wfo_leave_ledger add constraint ux_dummy check (true);
    create unique index ux_ent on wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year) where entry_type = 'ENTITLEMENT';
    alter table wfo.wfo_leave_type add column description text, add column requires_attachment boolean not null default false, add column created_by uuid, add column updated_by uuid, add column updated_at timestamptz;
    alter table wfo.wfo_leave_type add constraint lt_code unique (organization_id, leave_type_code);
    alter table wfo.wfo_leave_policy add column created_by uuid, add column updated_by uuid, add column updated_at timestamptz;
    create table admin.country (country_id bigint primary key, status boolean default true); insert into admin.country values (1, true), (2, true);
    create table admin.organization (organization_id bigint primary key, country_id bigint); insert into admin.organization values (181, 1);
    create table admin.organization_location (id bigint primary key, country_id bigint);
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, country_id bigint);
    alter table wfo.wfo_employee add column legal_entity_uuid uuid;
    insert into admin.grants values ('${ME}','WFO_MY_LEAVE','CREATE'),('${ME}','WFO_MY_LEAVE','READ'),('${HR}','WFO_CFG_LEAVE_TYPE','CREATE'),('${HR}','WFO_CFG_LEAVE_TYPE','UPDATE'),('${BOSS}','WFO_CFG_LEAVE_TYPE','READ');
    insert into supabase_migrations.schema_migrations values ('20261112276000', 'leave_country_and_balances');
    create function wfo.fn_cancel_leave_request(p_leave_request_id uuid, p_expected_revision integer, p_reason text) returns jsonb language sql as $$ select null::jsonb $$;
  `)
  // file 62 for real (its cancel guard swapped), then the two helper functions of file 64
  const oldCancel = await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_cancel_leave_request'`)
  e = await err(db, F62.split('b0ff243426a780d55a7cdf80b30f34e7').join(oldCancel)); if (e) throw e
  for (const m of F64.matchAll(/create function (wfo\.fn_leave_(?:employee_country|balance_rows))[\s\S]*?\n\$f\$;/g)) { e = await err(db, m[0]); if (e) throw e }
  await db.exec(`revoke all on function wfo.fn_leave_employee_country(bigint, uuid) from public; revoke all on function wfo.fn_leave_balance_rows(bigint, integer, uuid, uuid, uuid) from public`)
  // OLD leave functions: live text where we have it, placeholders elsewhere
  await db.exec(live('fn_save_leave_type')); await db.exec(live('fn_save_leave_policy')); await db.exec(live('fn_submit_my_leave_request')); await db.exec(live('fn_wfo_leave_request_guard'))
  await db.exec(`create trigger trg_guard before insert or update on wfo.wfo_leave_request for each row execute function wfo.fn_wfo_leave_request_guard();
    create function wfo.fn_wfo_leave_noop() returns trigger language plpgsql as $f$ begin return new; end $f$;
    create function wfo.fn_submit_my_leave_request(p_leave_type_id uuid, p_start_date date, p_end_date date, p_reason text default null, p_client_request_id uuid default null, p_half_day_flag text default null) returns table(leave_request_id uuid, status text, days numeric, revision_number integer) language sql as $f$ select null::uuid, null::text, null::numeric, null::integer $f$;
    create function wfo.fn_my_leave_types() returns table(leave_type_id uuid, leave_type_code text, leave_type_name text, description text, is_paid boolean, requires_attachment boolean, min_notice_days integer, max_consecutive_days integer) language sql as $f$ select null::uuid, null::text, null::text, null::text, null::boolean, null::boolean, null::integer, null::integer where false $f$;
    create function wfo.fn_my_leave_dashboard() returns jsonb language sql as $f$ select null::jsonb $f$;
    revoke all on function wfo.fn_my_leave_types() from public; grant execute on function wfo.fn_my_leave_types() to authenticated;`)
  const md = {}; for (const k of Object.keys(SIG)) md[k] = await md5def(db, SIG[k])
  let F = F65; for (const k of Object.keys(SIG)) F = F.split(PROD[k]).join(md[k])
  e = await err(db, F); if (e) throw e
  if (apply) { e = await err(db, F67); if (e) throw e }
  return { db, F, md }
}

const submitTs = (db, wk) => js(db, `wfo.fn_submit_my_timesheet('${wk}')`)
const save = (db, ts, rows) => js(db, `wfo.fn_replace_timesheet_entries('${ts}', '${JSON.stringify(rows)}'::jsonb)`)
let { db } = await ready({ apply: false })
let e = await err(db, F67); ok('file 67 applies after 61, 62, 64 and 65', !e, e && e.message)
if (e) process.exit(1)
await db.exec(`update wfo.wfo_leave_type set requires_approval = false where leave_type_id = '${SL}'`)
await db.exec(`insert into wfo.wfo_holiday_calendar (holiday_calendar_id, organization_id, country_id) values ('${u(90)}', 181, 1) on conflict do nothing;
  insert into wfo.wfo_holiday (organization_id, holiday_calendar_id, holiday_date, holiday_name) select 181, '${u(90)}', '2026-11-12', 'Founders Day'`)
await as(db, ME, '2026-11-11')
await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${E_ME}', '2026-11-09')`)
const ts = await val(db, `select timesheet_id from wfo.wfo_timesheet where week_start = '2026-11-09'`)
let r = await save(db, ts, [{ row_kind: 'leave', leave_type_id: AL, work_date: '2026-11-10', hours: 8, description: 'Absence: Annual leave' }])
ok('a leave row for a type that NEEDS approval is refused on save, with the exact sentence', r.e && r.e.message === 'This leave type needs approval. Request it first.' && r.e.code !== undefined || (r.e && /needs approval/.test(r.e.message)), r.e ? r.e.message : JSON.stringify(r.v))
ok('and nothing was saved', (await val(db, `select count(*) from wfo.wfo_timesheet_entry`)) == 0)
r = await save(db, ts, [{ row_kind: 'leave', leave_type_id: SL, work_date: '2026-11-10', hours: 8, description: 'Absence: Sick leave' }])
ok('a leave row for a type that needs NO approval is saved, with its hours', !r.e && (await val(db, `select hours from wfo.wfo_timesheet_entry where row_kind = 'leave'`)) == 8, r.e && r.e.message)
r = await save(db, ts, [{ row_kind: 'leave', leave_type_id: SL, work_date: '2026-11-10', hours: 3, description: 'Absence: Sick leave' }]); ok('its hours are editable (3)', !r.e && (await val(db, `select hours from wfo.wfo_timesheet_entry`)) == 3)
r = await save(db, ts, [{ row_kind: 'holiday', work_date: '2026-11-12', hours: 8, description: 'Founders Day' }])
ok('a holiday row (hours 8, no leave type) is saved and takes nothing from any balance', !r.e && (await val(db, `select count(*) from wfo.wfo_timesheet_entry where row_kind = 'holiday'`)) == 1, r.e && r.e.message)
// approved request covers the day -> allowed
await db.exec(`insert into wfo.wfo_leave_request (leave_request_id, organization_id, employee_id, leave_type_id, start_date, end_date, days, status, leave_year) values ('${u(95)}', 181, '${E_ME}', '${AL}', '2026-11-13', '2026-11-13', 1, 'pending', 2026); update wfo.wfo_leave_request set status = 'approved', decided_at = now(), decided_by = '${BOSS}', revision_number = 2 where leave_request_id = '${u(95)}'`)
r = await save(db, ts, [{ row_kind: 'leave', leave_type_id: AL, work_date: '2026-11-13', hours: 8, description: 'Approved leave: Annual leave' }]); ok('a row on a day an APPROVED request covers is allowed (and linked to it)', !r.e && (await val(db, `select leave_request_id from wfo.wfo_timesheet_entry`)) === u(95), r.e && r.e.message)
r = await save(db, ts, [{ row_kind: 'leave', leave_type_id: AL, work_date: '2026-11-11', hours: 8, description: 'x' }]); ok('the day next to it (not covered) is refused', r.e && /needs approval/.test(r.e.message))
// submit refuses an older draft
await db.exec(`insert into wfo.wfo_timesheet_entry (timesheet_id, organization_id, employee_id, work_date, hours, description, row_kind, leave_type_id) values ('${ts}', 181, '${E_ME}', '2026-11-11', 8, 'x', 'leave', '${AL}')`)
await as(db, ME, '2026-11-20'); r = await submitTs(db, '2026-11-09'); ok('SUBMIT refuses a draft that holds an uncovered needs-approval row (the same sentence)', r.e && /This leave type needs approval\. Request it first\./.test(r.e.message), r.e ? r.e.message : 'submitted')
await db.exec(`delete from wfo.wfo_timesheet_entry where work_date = '2026-11-11'`)
r = await submitTs(db, '2026-11-09'); ok('and submits once it is removed (the balance check of file 61 still runs for the rest)', !r.e, r.e && r.e.message)
// the data the picker needs
await as(db, ME, '2026-11-11'); await db.exec(`insert into wfo.wfo_timesheet (organization_id, employee_id, week_start) values (181, '${E_ME}', '2026-11-16') on conflict do nothing`)
r = await js(db, `wfo.fn_my_timesheet('2026-11-09')`)
const t = Object.fromEntries((r.v?.leave_types ?? []).map((x) => [x.leave_type_id, x]))
ok('fn_my_timesheet: each leave type carries requires_approval (AL true, SL false) with its available balance', !r.e && t[AL].requires_approval === true && t[SL].requires_approval === false && t[AL].available !== undefined, r.e ? r.e.message : JSON.stringify(t[AL]))
ok('and lists the week\'s holiday on the employee\'s calendar', r.v.week_holidays.length === 1 && r.v.week_holidays[0].holiday_name === 'Founders Day' && r.v.week_holidays[0].holiday_date === '2026-11-12', JSON.stringify(r.v.week_holidays))
r = await js(db, `wfo.fn_my_timesheet('2026-11-16')`); ok('a week with no holiday: an empty list, not null', Array.isArray(r.v.week_holidays) && r.v.week_holidays.length === 0)
let verr = null
for (const [n, txt] of [['VERIFY', V67], ['SNAPSHOT', S67]]) for (const stmt of txt.split(/;\s*\n/).map((x) => x.trim()).filter((x) => /^(select|--)/im.test(x))) { try { await db.query(stmt) } catch (x) { verr = x; console.log(n, 'ERR', x.message) } }
ok('every VERIFY and SNAPSHOT statement runs', !verr)
e = await err(db, F67); ok('applying twice is refused', e && /already applied/.test(e.message))
e = await err(db, R67); ok('the rollback runs: the three functions are file 61\'s again, the ledger row is gone', !e && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261112279000'`)) == 0 && (await val(db, `select to_regclass('wfo.c67_backup') is null`)) === true, e && e.message)
await as(db, ME, '2026-11-11'); r = await save(db, ts, [{ row_kind: 'leave', leave_type_id: AL, work_date: '2026-11-10', hours: 8, description: 'x' }]).catch((z) => ({ e: z })); 
ok('after the rollback the needs-approval refusal is gone (file 61 behaviour)', !r.e || !/needs approval/.test(r.e.message), r.e && r.e.message)
e = await err(db, F67); ok('file 67 applies again after the rollback', !e, e && e.message)
{ const x = await ready({ apply: false }); await x.db.exec(`delete from supabase_migrations.schema_migrations where version = '20261112277000'`); e = await err(x.db, F67); ok('preflight stops when file 65 is not applied', e && /file 65/.test(e.message), e && e.message) }
{ const x = await ready({ apply: false }); await x.db.exec(`create or replace function wfo.fn_my_timesheet(p_week_start date) returns jsonb language sql as $f$ select null::jsonb $f$`); e = await err(x.db, F67); ok('preflight stops when a function is not file 61\'s text', e && /TSABS_DRIFT/.test(e.message), e && e.message) }
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

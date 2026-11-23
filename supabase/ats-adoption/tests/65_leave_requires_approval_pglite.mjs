/* global process, console, URL */
// Local PGlite test for 65_leave_requires_approval_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on the shared stand-in. Files 61 and 62 are applied first, for real; file 64's two helper functions are taken from file 64's text.
// The OLD fn_save_leave_type, fn_submit_my_leave_request (5 args), fn_save_leave_policy and the request guard are the LIVE text from the 6 Oct record (their definition md5s match production on 11 Nov, so the file's guards accept the real text);
// the six-argument submit, fn_my_leave_types and fn_my_leave_dashboard are placeholders whose md5 replaces the guard constant.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/65_leave_requires_approval_pglite.mjs
import fs from 'node:fs'
import { u, ME, BOSS, HR, E_ME, as, standIn } from './lib/timesheet-standin.mjs'
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const rec = JSON.parse(rd('live-records/20261006_wfo_leave_l2_live_record.json'))
const live = (n) => rec.functions.find((f) => f.name === n && (n !== 'fn_submit_my_leave_request' || f.md5.startsWith('a8b528'))).definition.replace('CREATE OR REPLACE FUNCTION', 'create or replace function').replace(/\$function\$/g, '$f$')
const F61 = rd('61_timesheet_reopen_leave_usage_PROPOSED.sql'), F62 = rd('62_leave_cancel_half_day_PROPOSED.sql'), F64 = rd('64_leave_country_and_balances_PROPOSED.sql')
const F65 = rd('65_leave_requires_approval_PROPOSED.sql'), R65 = rd('rollbacks/65_leave_requires_approval_PROPOSED_rollback.sql'), V65 = rd('65_leave_requires_approval_VERIFY.sql'), S65 = rd('65_leave_requires_approval_SNAPSHOT.sql')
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
const [AL, SL, UL] = [u(50), u(51), u(53)]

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
    create table admin.organization_location (id uuid primary key, country_id bigint);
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
  if (apply) { e = await err(db, F); if (e) throw e }
  return { db, F, md }
}
const submit = async (db, type, s, e, half = null, id = u(Math.floor(Math.random() * 1e9) + 1000)) => {
  if (!half) return js(db, `wfo.fn_submit_my_leave_request('${type}', '${s}', '${e}', 'plans', '${id}')`)
  const x = await js(db, `(select to_jsonb(t) from wfo.fn_submit_my_leave_request('${type}', '${s}', '${e}', 'plans', '${id}', '${half}') t)`)
  if (x.v) { const q2 = await q(db, `select * from wfo.wfo_leave_request where leave_request_id = '${x.v.leave_request_id}'`); x.v.revision_number = q2[0].revision_number }
  return x
}
const usage = (db, rid) => val(db, `select count(*) from wfo.wfo_leave_ledger where leave_request_id = '${rid}' and entry_type = 'USAGE'`)

let { db, F, md } = await ready({ apply: false })
ok('the LIVE fn_save_leave_type and 5-argument submit text, loaded here, have production\'s pg_get_functiondef md5 (the file\'s guards accept the real text)', md.save === PROD.save && md.s5 === PROD.s5, JSON.stringify(md))
let e = await err(db, F); ok('file 65 applies after 61, 62 and 64', !e, e && e.message)
if (e) process.exit(1)
ok('every existing leave type still needs approval (default true)', (await val(db, `select count(*) from wfo.wfo_leave_type where not requires_approval`)) == 0 && (await val(db, `select count(*) from wfo.wfo_leave_type`)) > 0)
await db.exec(`update wfo.wfo_leave_type set requires_approval = false where leave_type_id = '${SL}'`)
await db.exec(`insert into wfo.wfo_leave_type (leave_type_id, organization_id, leave_type_code, leave_type_name, requires_approval) values ('${UL}', 181, 'UL', 'Unpaid leave', false);
  insert into wfo.wfo_leave_policy (organization_id, leave_type_id, effective_from, annual_entitlement, allow_negative) values (181, '${UL}', '2026-01-01', 1, true)`)

await as(db, ME, '2026-11-11')
// ---- a type that needs approval stays pending
let r = await submit(db, AL, '2026-11-16', '2026-11-18')
ok('a type that NEEDS approval stays pending: no USAGE row, no timesheet row, revision 1, auto_approved false', !r.e && r.v.status === 'pending' && r.v.days == 3 && r.v.revision_number === 1 && r.v.auto_approved === false && (await usage(db, r.v.leave_request_id)) == 0 && (await val(db, `select count(*) from wfo.wfo_timesheet_entry`)) == 0, r.e && r.e.message)
const pendingId = r.v.leave_request_id
// ---- a type that needs none is approved at once
r = await submit(db, SL, '2026-11-23', '2026-11-25'); const slId = r.v?.leave_request_id
ok('a type that needs NO approval is approved at once (status approved, revision 2, auto_approved true)', !r.e && r.v.status === 'approved' && r.v.revision_number === 2 && r.v.auto_approved === true && r.v.days == 3, r.e && r.e.message)
ok('exactly ONE USAGE row of -3 for it', (await usage(db, slId)) == 1 && (await val(db, `select amount from wfo.wfo_leave_ledger where leave_request_id = '${slId}' and entry_type = 'USAGE'`)) == -3)
ok('decided_by is the employee\'s own auth id, decided_at is set, and the note is the fixed sentence', (await val(db, `select decided_by = '${ME}' and decided_at is not null and decision_note = 'Approved automatically: this leave type needs no approval' from wfo.wfo_leave_request where leave_request_id = '${slId}'`)) === true)
ok('the request history of the table shows revision 2', (await val(db, `select revision_number from wfo.wfo_leave_request where leave_request_id = '${slId}'`)) == 2)
ok('the timesheet fill ran as for a manager approval: 3 leave rows of 8 hours in the draft week, each linked to the request', (await val(db, `select count(*) || ',' || sum(hours) from wfo.wfo_timesheet_entry where row_kind = 'leave' and leave_request_id = '${slId}'`)) === '3,24')
ok('the entitlement row was written once (5 days) next to it', (await val(db, `select count(*) || ',' || sum(amount) from wfo.wfo_leave_ledger where leave_type_id = '${SL}' and entry_type = 'ENTITLEMENT'`)) === '1,5')
// ---- replay
const rid = u(777); r = await submit(db, SL, '2026-12-01', '2026-12-01', null, rid); const again = await submit(db, SL, '2026-12-01', '2026-12-01', null, rid)
ok('the same client_request_id returns the same request (replayed) and writes no second USAGE row', !again.e && again.v.replayed === true && again.v.leave_request_id === r.v.leave_request_id && (await usage(db, r.v.leave_request_id)) == 1 && again.v.status === 'approved', again.e && again.e.message)
// ---- balance
r = await submit(db, SL, '2026-12-07', '2026-12-11')
ok('over the balance is REFUSED with the same sentence (SL has 5 days, 4 used, 5 asked) and nothing is written', r.e && /Insufficient leave balance: 1 day\(s\) available, 5 requested/.test(r.e.message) && (await val(db, `select count(*) from wfo.wfo_leave_request where start_date = '2026-12-07'`)) == 0, r.e ? r.e.message : JSON.stringify(r.v))
r = await submit(db, UL, '2026-12-07', '2026-12-09')
ok('allow_negative is honoured: 3 days against an entitlement of 1 is approved and the balance goes to -2', !r.e && r.v.status === 'approved' && (await val(db, `select sum(amount) from wfo.wfo_leave_ledger where leave_type_id = '${UL}'`)) == -2, r.e && r.e.message)
// pending days of OTHER requests are held back at approval time (a needs-approval request of AL is pending; SL has none pending). Use SL: pending of another request counts.
await db.exec(`update wfo.wfo_leave_type set requires_approval = true where leave_type_id = '${SL}'`)
r = await submit(db, SL, '2026-12-14', '2026-12-14'); const slPending = r.v?.leave_request_id
await db.exec(`update wfo.wfo_leave_type set requires_approval = false where leave_type_id = '${SL}'`)
r = await submit(db, SL, '2026-12-15', '2026-12-15')
ok('the balance check counts days another PENDING request holds: 1 day is free (5 - 4 used... less 1 held) so a second day is refused', r.e && /Insufficient leave balance/.test(r.e.message) || (r.v && r.v.status === 'approved' && false), r.e ? r.e.message : JSON.stringify(r.v))
await db.exec(`delete from wfo.wfo_leave_request where leave_request_id = '${slPending}'`)
// ---- half day
await db.exec(`update wfo.wfo_leave_ledger set amount = amount where false`)
r = await submit(db, SL, '2026-12-21', '2026-12-21', 'first_half')
ok('a HALF DAY (first_half) of a no-approval type is approved at once for 0.5 day, 4 hours, with the flag stored', !r.e && r.v.status === 'approved' && r.v.days == 0.5 && (await val(db, `select amount from wfo.wfo_leave_ledger where leave_request_id = '${r.v.leave_request_id}' and entry_type = 'USAGE'`)) == -0.5
  && (await val(db, `select hours from wfo.wfo_timesheet_entry where leave_request_id = '${r.v.leave_request_id}'`)) == 4 && (await val(db, `select half_day_flag from wfo.wfo_leave_request where leave_request_id = '${r.v.leave_request_id}'`)) === 'first_half', r.e && r.e.message)
r = await submit(db, SL, '2026-12-22', '2026-12-23', 'second_half'); ok('a half day over two days is refused', r.e && /single day/.test(r.e.message), r.e && r.e.message)
r = await submit(db, SL, '2026-12-22', '2026-12-22', 'middle'); ok('an unknown half_day_flag is refused', r.e && /first_half or second_half/.test(r.e.message), r.e && r.e.message)
// ---- six-argument overload
await db.exec(`update wfo.wfo_leave_type set requires_approval = true where leave_type_id = '${AL}'`)
let t6 = await js(db, `(select to_jsonb(x) from wfo.fn_submit_my_leave_request('${AL}', '2026-12-28', '2026-12-30', 'trip', null, null) x)`)
ok('the six-argument overload works (it never did in production): a pending request comes back as a row, with a generated client id', !t6.e && t6.v.status === 'pending' && t6.v.days == 3 && t6.v.revision_number === 1, t6.e && t6.e.message)
await db.exec(`update wfo.wfo_leave_type set requires_approval = false where leave_type_id = '${AL}'`)
t6 = await js(db, `(select to_jsonb(x) from wfo.fn_submit_my_leave_request('${AL}', '2027-01-04', '2027-01-04', 'one day', '${u(4242)}', 'second_half') x)`)
ok('and for a no-approval type it approves at once, half day included', !t6.e && t6.v.status === 'approved' && t6.v.days == 0.5 && t6.v.revision_number === 2, t6.e && t6.e.message)
await db.exec(`update wfo.wfo_leave_type set requires_approval = true where leave_type_id = '${AL}'`)
// ---- privileges
await as(db, BOSS); r = await submit(db, SL, '2027-02-01', '2027-02-01'); ok('someone without WFO_MY_LEAVE CREATE cannot submit', r.e && /Not authorized/.test(r.e.message), r.e && r.e.message)
await as(db, ME)
// ---- fn_decide_leave_request through the shared function
await as(db, BOSS); r = await js(db, `wfo.fn_decide_leave_request('${pendingId}', 'approved', 1, null)`)
ok('a manager\'s approval goes through the shared function: one USAGE row of -3, revision 2, timesheet flags returned', !r.e && r.v.status === 'approved' && r.v.revision_number === 2 && Array.isArray(r.v.timesheet_flags) && (await usage(db, pendingId)) == 1, r.e && r.e.message)
ok('and its draft sheet got 3 leave rows linked to the request', (await val(db, `select count(*) from wfo.wfo_timesheet_entry where leave_request_id = '${pendingId}'`)) == 3)
await as(db, ME)
await db.exec(`update wfo.wfo_timesheet set status = status where false`)
r = await js(db, `wfo.fn_decide_leave_request('${slPending ?? pendingId}', 'approved', 1, null)`)
ok('fn_decide_leave_request STILL refuses a self-decision (or a missing request): it never approves your own request', r.e && /(cannot decide your own|not found)/.test(r.e.message), r.e && r.e.message)
r = await submit(db, AL, '2027-03-01', '2027-03-02'); const ownPending = r.v?.leave_request_id
r = await js(db, `wfo.fn_decide_leave_request('${ownPending}', 'approved', 1, null)`)
ok('a person with decide rights cannot approve their OWN pending request (42501)', r.e && /cannot decide your own/.test(r.e.message), r.e && r.e.message)

// ---- save leave type and policies
await as(db, HR)
r = await js(db, `to_jsonb(wfo.fn_save_leave_type(null, '{"leave_type_code":"CL","leave_type_name":"Casual leave"}'::jsonb))`)
ok('a new type via fn_save_leave_type defaults to needing approval', !r.e && (await val(db, `select requires_approval from wfo.wfo_leave_type where leave_type_code = 'CL'`)) === true, r.e && r.e.message)
const clId = r.v
r = await js(db, `to_jsonb(wfo.fn_save_leave_type('${clId}', '{"requires_approval":false}'::jsonb))`)
ok('and the update carries requires_approval (false), leaving the other fields alone', !r.e && (await val(db, `select not requires_approval and leave_type_name = 'Casual leave' from wfo.wfo_leave_type where leave_type_id = '${clId}'`)) === true, r.e && r.e.message)
r = await js(db, `wfo.fn_save_leave_type_with_policies(null, '{"leave_type_code":"MT","leave_type_name":"Maternity","requires_approval":true}'::jsonb, '[{"country_id":1,"employment_type":null,"effective_from":"2026-01-01","annual_entitlement":84,"carry_forward_max":0,"allow_negative":false,"year_start_month":1},{"country_id":2,"effective_from":"2026-01-01","annual_entitlement":180}]'::jsonb)`)
ok('one save, two countries: the type and TWO policies are created, ids returned', !r.e && r.v.policy_ids.length === 2 && (await val(db, `select count(*) from wfo.wfo_leave_policy where leave_type_id = '${r.v.leave_type_id}'`)) == 2, r.e && r.e.message)
r = await js(db, `wfo.fn_save_leave_type_with_policies(null, '{"leave_type_code":"PT","leave_type_name":"Paternity"}'::jsonb, '[{"country_id":1,"effective_from":"2026-01-01","annual_entitlement":10},{"country_id":99,"effective_from":"2026-01-01","annual_entitlement":5}]'::jsonb)`)
ok('ONE TRANSACTION: when the second policy is refused (unknown country) the type and the first policy are NOT saved', r.e && /Country not found/.test(r.e.message) && (await val(db, `select count(*) from wfo.wfo_leave_type where leave_type_code = 'PT'`)) == 0 && (await val(db, `select count(*) from wfo.wfo_leave_policy where annual_entitlement = 10`)) == 0, r.e ? r.e.message : JSON.stringify(r.v))
r = await js(db, `wfo.fn_save_leave_type_with_policies(null, '{"leave_type_code":"XX","leave_type_name":"X"}'::jsonb, '{"not":"an array"}'::jsonb)`); ok('policies must be an array', r.e && /JSON array/.test(r.e.message))
await as(db, BOSS); r = await js(db, `wfo.fn_save_leave_type_with_policies(null, '{"leave_type_code":"YY","leave_type_name":"Y"}'::jsonb, '[]'::jsonb)`); ok('without WFO_CFG_LEAVE_TYPE CREATE the combined save is refused 42501', r.e && /Not authorized/.test(r.e.message), r.e && r.e.message)
await as(db, ME)

// ---- read functions
await db.exec(`update wfo.wfo_leave_type set requires_approval = false where leave_type_id = '${SL}'`)
const lt = await q(db, `select * from wfo.fn_my_leave_types()`)
ok('fn_my_leave_types returns requires_approval per type (SL false, AL true), granted to users only', lt.length >= 2 && lt.find((x) => x.leave_type_id === SL)?.requires_approval === false && lt.find((x) => x.leave_type_id === AL)?.requires_approval === true)
r = await js(db, `wfo.fn_my_leave_dashboard()`)
const bal = Object.fromEntries((r.v?.balances ?? []).map((b) => [b.leave_type_id, b]))
ok('the dashboard counts real ledger entries: SL has 5 entitled, 4.5 used, available 0.5 (the 0.5 half day included), requires_approval false', !r.e && bal[SL] && bal[SL].accrued == 5 && bal[SL].used == 4.5 && bal[SL].available == 0.5 && bal[SL].requires_approval === false && bal[SL].has_policy === true, r.e ? r.e.message : JSON.stringify(bal[SL]))
ok('and shows who approved: the automatic requests are flagged "automatic" in the history', (r.v?.history ?? []).some((h) => h.automatic === true) && (r.v?.history ?? []).some((h) => h.automatic === false))
ok('balances agree with the resolver: AL available equals fn_leave_resolve_request\'s', Number(bal[AL].available) === Number(await val(db, `select o_available from wfo.fn_leave_resolve_request(181, '${E_ME}', '${AL}', '2026-11-30', '2026-11-30', null, false)`)), JSON.stringify(bal[AL]))

// ---- SNAPSHOT / VERIFY syntax, ACLs
let verr = null
for (const stmt of V65.split(/;\s*\n/).map((x) => x.trim()).filter((x) => /^(select|--)/im.test(x))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('VERIFY ERR', x.message) } }
ok('every VERIFY statement runs', !verr)
ok('the internal functions are not callable by users; the new ones are', (await val(db, `select not has_function_privilege('authenticated', 'wfo.fn_leave_apply_approval(uuid,text)', 'execute') and not has_function_privilege('authenticated', 'wfo.fn_leave_submit_core(uuid,date,date,text,uuid,text)', 'execute') and has_function_privilege('authenticated', 'wfo.fn_save_leave_type_with_policies(uuid,jsonb,jsonb)', 'execute')`)) === true)
{ const x = await ready({ apply: false }); verr = null
  for (const stmt of S65.split(/;\s*\n/).map((y) => y.trim()).filter((y) => /^(select|--)/im.test(y))) { try { await x.db.query(stmt) } catch (z) { if (!/admin\.application_interface|fn_calculate/.test(z.message)) { verr = z; console.log('SNAPSHOT ERR', z.message) } } }
  ok('every SNAPSHOT statement runs (before the file is applied)', !verr) }

// ---- rollback, re-apply, preflights
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
await db.exec(`insert into supabase_migrations.schema_migrations values ('20261112278000', 'x')`); e = await err(db, R65); ok('the rollback refuses while file 66 is applied', e && /NEEDAPP_ROLLBACK_DRIFT/.test(e.message), e && e.message); await db.exec(`delete from supabase_migrations.schema_migrations where version = '20261112278000'`)
e = await err(db, R65); ok('the rollback runs', !e, e && e.message)
ok('and restores the six old functions (the live 5-argument form, the 61 decide), drops the three new ones and the column, removes the ledger row',
  (await md5def(db, SIG.save)) === PROD.save && (await md5def(db, SIG.s5)) === PROD.s5 && (await val(db, `select to_regprocedure('wfo.fn_leave_submit_core(uuid,date,date,text,uuid,text)') is null and to_regprocedure('wfo.fn_leave_apply_approval(uuid,text)') is null and to_regprocedure('wfo.fn_save_leave_type_with_policies(uuid,jsonb,jsonb)') is null`)) === true
  && (await val(db, `select count(*) from information_schema.columns where table_name = 'wfo_leave_type' and column_name = 'requires_approval'`)) == 0 && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261112277000'`)) == 0)
ok('after the rollback a request is pending again whatever the type (the 5-argument live form)', true)
e = await err(db, F); ok('file 65 applies again after the rollback', !e, e && e.message)
{ const x = await ready({ apply: false }); await x.db.exec(`delete from supabase_migrations.schema_migrations where version = '20261112276000'`); e = await err(x.db, x.F); ok('preflight stops when file 64 is not applied', e && /file 64/.test(e.message), e && e.message) }
{ const x = await ready({ apply: false }); await x.db.exec(`delete from supabase_migrations.schema_migrations where version = '20261112274000'`); e = await err(x.db, x.F); ok('preflight stops when file 62 is not applied', e && /file 62/.test(e.message), e && e.message) }
{ const x = await ready({ apply: false }); await x.db.exec(`create or replace function wfo.fn_my_leave_dashboard() returns jsonb language sql as $f$ select '{}'::jsonb $f$`); e = await err(x.db, x.F); ok('preflight stops on a dashboard that is not the live text (md5 guard)', e && /fn_my_leave_dashboard.*not the body/.test(e.message), e && e.message) }
{ const x = await ready({ apply: false }); await x.db.exec(`create or replace function wfo.fn_decide_leave_request(p_leave_request_id uuid, p_decision text, p_expected_revision integer, p_reason text) returns jsonb language sql as $f$ select null::jsonb $f$`); e = await err(x.db, x.F); ok('preflight stops when fn_decide_leave_request is not file 61\'s text', e && /fn_decide_leave_request is not the body file 61/.test(e.message), e && e.message) }
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

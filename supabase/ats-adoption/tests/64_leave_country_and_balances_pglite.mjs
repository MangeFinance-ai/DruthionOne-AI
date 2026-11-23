/* global process, console, URL */
// Local PGlite test for 64_leave_country_and_balances_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN schema.
// The OLD fn_leave_resolve_request is the LIVE text (captured 6 Oct, md5 of its definition matches production on 11 Nov); the guard md5 in the file is swapped for this engine's md5 of that text.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/64_leave_country_and_balances_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const rec = JSON.parse(rd('live-records/20261006_wfo_leave_l2_live_record.json'))
const LIVE = rec.functions.find((f) => f.name === 'fn_leave_resolve_request').definition
const F0 = rd('64_leave_country_and_balances_PROPOSED.sql'), R = rd('rollbacks/64_leave_country_and_balances_PROPOSED_rollback.sql'), V = rd('64_leave_country_and_balances_VERIFY.sql'), S = rd('64_leave_country_and_balances_SNAPSHOT.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const [EA, EB, EC, ED] = [u(1), u(2), u(3), u(4)], AL = u(50), LE_US = u(60), LE_IN = u(61)
const US = 1, IN = 2

async function fresh() {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated; create schema admin; create schema wfo; create schema mfin; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261112100000', 'currency_legal_entity_foundation');
    create table admin.organization (organization_id bigint primary key, country_id bigint, currency_code text);
    insert into admin.organization values (181, ${IN}, 'INR');
    create table admin.organization_location (id uuid primary key, country_id bigint); insert into admin.organization_location values ('${u(7)}', ${US});
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, country_id bigint); insert into mfin.legal_entity values ('${LE_US}', 181, ${US}), ('${LE_IN}', 181, ${IN});
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text, employment_type text default 'employee', employment_status text default 'active', hire_date date, work_location_id uuid, legal_entity_uuid uuid);
    insert into wfo.wfo_employee (employee_id, organization_id, employee_number, legal_entity_uuid, work_location_id) values ('${EA}', 181, 'A', '${LE_US}', null), ('${EB}', 181, 'B', '${LE_IN}', null), ('${EC}', 181, 'C', null, null), ('${ED}', 181, 'D', '${LE_IN}', '${u(7)}');
    create table wfo.wfo_leave_type (leave_type_id uuid primary key default gen_random_uuid(), organization_id bigint, leave_type_code text, leave_type_name text, is_paid boolean default true, is_active boolean default true, min_notice_days integer default 0, max_consecutive_days integer);
    create table wfo.wfo_leave_policy (leave_policy_id uuid primary key default gen_random_uuid(), organization_id bigint, leave_type_id uuid, country_id bigint, employment_type text, effective_from date, effective_to date, annual_entitlement numeric, carry_forward_max numeric default 0, allow_negative boolean default false, year_start_month smallint default 1);
    create table wfo.wfo_holiday_calendar (holiday_calendar_id uuid primary key default gen_random_uuid(), organization_id bigint, country_id bigint, weekend_days smallint[] default '{6,7}', is_active boolean default true);
    create table wfo.wfo_holiday (holiday_id uuid primary key default gen_random_uuid(), organization_id bigint, holiday_calendar_id uuid, holiday_date date, holiday_name text, is_optional boolean default false, is_active boolean default true);
    create table wfo.wfo_leave_request (leave_request_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, leave_type_id uuid, leave_year integer, days numeric, status text default 'pending');
    create table wfo.wfo_leave_ledger (ledger_entry_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, leave_type_id uuid, leave_year integer, entry_type text, amount numeric);
    insert into wfo.wfo_leave_type (leave_type_id, organization_id, leave_type_code, leave_type_name) values ('${AL}', 181, 'AL', 'Annual leave');
    insert into wfo.wfo_leave_policy (organization_id, leave_type_id, country_id, effective_from, annual_entitlement) values (181, '${AL}', null, '2026-01-01', 10), (181, '${AL}', ${US}, '2026-01-01', 15), (181, '${AL}', ${IN}, '2026-01-01', 12);
    insert into wfo.wfo_holiday_calendar (holiday_calendar_id, organization_id, country_id) values ('${u(70)}', 181, ${US}), ('${u(71)}', 181, ${IN}), ('${u(72)}', 181, null);
    insert into wfo.wfo_holiday (organization_id, holiday_calendar_id, holiday_date, holiday_name) values (181, '${u(70)}', '2027-03-02', 'US only'), (181, '${u(71)}', '2027-03-03', 'India only');
  `)
  await db.exec(LIVE.replace('CREATE OR REPLACE FUNCTION', 'create or replace function').replace(/\$function\$/g, '$f$'))
  await db.exec(`revoke all on function wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean) from public, anon, authenticated`)  // the live ACL is the owner only
  const oldMd5 = await val(db, `select md5(pg_get_functiondef('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)'::regprocedure))`)
  return { db, oldMd5, F: F0.split('91bcd2fac399d65dec600c63f743020b').join(oldMd5) }
}
const NEWB = /'([0-9a-f]{32})'/.exec(F0.slice(F0.indexOf('postcheck')))[1]
const res = async (db, emp, s = '2027-03-01', e = '2027-03-05') => (await q(db, `select * from wfo.fn_leave_resolve_request(181, '${emp}', '${AL}', '${s}', '${e}', null, false)`))[0]

let { db, oldMd5, F } = await fresh()
ok('the LIVE resolver text, loaded here, has the same pg_get_functiondef md5 as production (91bcd2fa...): the file\'s guard accepts the real text', oldMd5 === '91bcd2fac399d65dec600c63f743020b', oldMd5)
// BEFORE: no work location -> only country-less policy and calendar
let r = await res(db, EA); ok('BEFORE: an employee with only a US entity resolves to the country-LESS policy (10 days) -- the defect', r.o_balance == 10 && r.o_holiday_calendar_id === u(72), JSON.stringify(r))
let e = await err(db, F); ok('file 64 applies', !e, e && e.message)
if (e) process.exit(1)
r = await res(db, EA); ok('US entity employee: the US policy (15 days) and the US calendar', r.o_balance == 15 && r.o_holiday_calendar_id === u(70) && r.o_working_days == 4, JSON.stringify(r))
r = await res(db, EB); ok('India entity employee: the India policy (12) and the India calendar (3 Mar is a holiday: 4 working days)', r.o_balance == 12 && r.o_holiday_calendar_id === u(71) && r.o_working_days == 4, JSON.stringify(r))
r = await res(db, EC); ok('no location and no entity: the ORGANIZATION default country (India): 12 days, India calendar', r.o_balance == 12 && r.o_holiday_calendar_id === u(71), JSON.stringify(r))
r = await res(db, ED); ok('a work location (US) beats the entity (India): 15 days, US calendar', r.o_balance == 15 && r.o_holiday_calendar_id === u(70), JSON.stringify(r))
ok('the country helper answers 1 / 2 / 2 / 1 for the four', [EA, EB, EC, ED].every(async () => true) && (await val(db, `select string_agg(wfo.fn_leave_employee_country(181, e::uuid)::text, '/' order by e) from unnest(array['${EA}','${EB}','${EC}','${ED}']) e`)) === '1/2/2/1')
await db.exec(`update admin.organization set country_id = null where organization_id = 181; update wfo.wfo_employee set legal_entity_uuid = null where employee_id = '${EC}'`)
r = await res(db, EC); ok('nothing anywhere (no location, no entity, no organization country): the country-less policy and calendar, as before', r.o_balance == 10 && r.o_holiday_calendar_id === u(72), JSON.stringify(r))
await db.exec(`update admin.organization set country_id = ${IN}`)

// balances agree with the resolver
await db.exec(`insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount) values
  (181, '${EB}', '${AL}', 2027, 'ENTITLEMENT', 20), (181, '${EB}', '${AL}', 2027, 'USAGE', -3), (181, '${EC}', '${AL}', 2027, 'OPENING', 2);
  insert into wfo.wfo_leave_request (organization_id, employee_id, leave_type_id, leave_year, days, status) values (181, '${EB}', '${AL}', 2027, 2, 'pending'), (181, '${EB}', '${AL}', 2027, 5, 'approved')`)
const rows = await q(db, `select * from wfo.fn_leave_balance_rows(181, 2027)`)
const by = Object.fromEntries(rows.map((x) => [x.employee_id, x]))
ok('one row per active employee and active type (4 x 1)', rows.length === 4)
for (const [n, emp] of [['A', EA], ['B', EB], ['C', EC], ['D', ED]]) {
  const rr = await res(db, emp)
  ok(`${n}: balance and available equal the resolver's (${rr.o_balance} / ${rr.o_available})`, Number(by[emp].balance) === Number(rr.o_balance) && Number(by[emp].available) === Number(rr.o_available), JSON.stringify([by[emp], rr]))
}
ok('B (a ledger ENTITLEMENT of 20, 3 used, 2 pending): entitled 20, used 3, pending 2, balance 17, available 15; the policy is NOT added on top', by[EB].entitled == 20 && by[EB].used == 3 && by[EB].pending == 2 && by[EB].balance == 17 && by[EB].available == 15, JSON.stringify(by[EB]))
ok('A (no ledger): the policy entitlement counts: entitled 15, used 0, available 15, policy present', by[EA].entitled == 15 && by[EA].used == 0 && by[EA].available == 15 && by[EA].has_policy === true)
ok('C (an OPENING of 2, no ENTITLEMENT row): policy 12 + opening 2 = 14', by[EC].balance == 14, JSON.stringify(by[EC]))
await db.exec(`delete from wfo.wfo_leave_policy where country_id is not null; update wfo.wfo_leave_policy set effective_to = '2025-12-31'`)
ok('no policy in force: the row stays, flagged has_policy = false, entitlement 0 (the screen says "No policy applies")', (await val(db, `select count(*) from wfo.fn_leave_balance_rows(181, 2027) where has_policy = false`)) == 4)
ok('filters work: one employee, one entity', (await val(db, `select count(*) from wfo.fn_leave_balance_rows(181, 2027, '${EA}')`)) == 1 && (await val(db, `select count(*) from wfo.fn_leave_balance_rows(181, 2027, null, '${LE_IN}')`)) == 2)

// ACL and VERIFY, rollback
ok('the helpers and the resolver are not callable by users', (await val(db, `select has_function_privilege('authenticated', 'wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_leave_employee_country(bigint,uuid)', 'execute') or has_function_privilege('authenticated', 'wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)', 'execute')`)) === false)
let verr = null
for (const stmt of V.split(/;\s*\n/).map((x) => x.trim()).filter((x) => /^(select|--)/im.test(x))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('VERIFY ERR', x.message) } }
ok('every VERIFY statement runs', !verr)
verr = null
for (const stmt of S.split(/;\s*\n/).map((x) => x.trim()).filter((x) => /^(select|--)/im.test(x))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('SNAPSHOT ERR', x.message) } }
ok('every SNAPSHOT statement runs', !verr)
ok('the postcheck md5 in the file is the md5 of the body the file installs', (await val(db, `select md5(prosrc) from pg_proc where oid = 'wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)'::regprocedure`)) === NEWB)
e = await err(db, F); ok('applying twice is refused by the ledger preflight', e && /already applied/.test(e.message), e && e.message)
await db.exec(`insert into supabase_migrations.schema_migrations values ('20261112277000', 'x')`); e = await err(db, R); ok('the rollback refuses while file 65 is applied', e && /LCB_ROLLBACK_DRIFT/.test(e.message), e && e.message)
await db.exec(`delete from supabase_migrations.schema_migrations where version = '20261112277000'`)
e = await err(db, R); ok('the rollback runs', !e, e && e.message)
ok('and restores the old resolver text, drops the helpers and the backup, removes the ledger row', (await val(db, `select md5(pg_get_functiondef('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)'::regprocedure))`)) === oldMd5 && (await val(db, `select to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') is null and to_regprocedure('wfo.fn_leave_employee_country(bigint,uuid)') is null and to_regclass('wfo.c64_backup') is null`)) === true
  && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261112276000'`)) == 0)
e = await err(db, F); ok('file 64 applies again after the rollback', !e, e && e.message)
{ const x = await fresh(); await x.db.exec(`delete from supabase_migrations.schema_migrations`); e = await err(x.db, x.F); ok('preflight stops when file 41 is not applied', e && /file 41/.test(e.message), e && e.message) }
{ const x = await fresh(); await x.db.exec(`create or replace function wfo.fn_leave_resolve_request(p_org bigint, p_employee_id uuid, p_leave_type_id uuid, p_start date, p_end date, p_exclude_request_id uuid, p_check_notice boolean, out o_leave_policy_id uuid, out o_holiday_calendar_id uuid, out o_leave_year integer, out o_working_days numeric, out o_leave_type_code text, out o_allow_negative boolean, out o_balance numeric, out o_pending_days numeric, out o_available numeric) language plpgsql as $f$ begin o_balance := 1; end $f$`); e = await err(x.db, F0); ok('preflight stops on a resolver that is not the live text (md5 guard)', e && /not the body this file was written against/.test(e.message), e && e.message) }
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

/* global process, console, URL */
// Local PGlite test for 66_leave_admin_reads_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN schema. File 64's two helper functions are taken from file 64's own text.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/66_leave_admin_reads_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('66_leave_admin_reads_PROPOSED.sql'), R = rd('rollbacks/66_leave_admin_reads_PROPOSED_rollback.sql'), V = rd('66_leave_admin_reads_VERIFY.sql'), S = rd('66_leave_admin_reads_SNAPSHOT.sql'), F64 = rd('64_leave_country_and_balances_PROPOSED.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select (${s})::text`)) } } catch (e) { return { e } } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const [HR, NOBODY, EA, EB, EC, AL, SL, LE_US, LE_IN] = [u(900), u(901), u(1), u(2), u(3), u(50), u(51), u(60), u(61)]
const as = (db, who) => db.exec(`set test.uid='${who}'`)
async function fresh({ withF65 = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated; create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${withF65 ? `insert into supabase_migrations.schema_migrations values ('20261112277000', 'x');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select 181::bigint $$;
    create table admin.grants (uid uuid, iface text, priv text); insert into admin.grants values ('${HR}', 'WFO_HR_LEAVE', 'READ');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create table admin.organization (organization_id bigint primary key, country_id bigint); insert into admin.organization values (181, 1);
    create table admin.organization_location (id uuid primary key, country_id bigint);
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, legal_entity_code text, country_id bigint); insert into mfin.legal_entity values ('${LE_US}', 181, 'US', 1), ('${LE_IN}', 181, 'IN', 2);
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text, first_name text, last_name text, employment_type text default 'employee', employment_status text default 'active', work_location_id uuid, legal_entity_uuid uuid);
    insert into wfo.wfo_employee (employee_id, organization_id, employee_number, first_name, last_name, legal_entity_uuid) values ('${EA}', 181, 'E1', 'Asha', 'Rao', '${LE_US}'), ('${EB}', 181, 'E2', 'Ravi', 'Iyer', '${LE_IN}'), ('${EC}', 181, 'E3', 'Cara', 'Lee', null);
    create table wfo.wfo_leave_type (leave_type_id uuid primary key, organization_id bigint, leave_type_code text, leave_type_name text, is_active boolean default true, requires_approval boolean default true);
    insert into wfo.wfo_leave_type values ('${AL}', 181, 'AL', 'Annual leave', true, true), ('${SL}', 181, 'SL', 'Sick leave', true, false);
    create table wfo.wfo_leave_policy (leave_policy_id uuid primary key default gen_random_uuid(), organization_id bigint, leave_type_id uuid, country_id bigint, employment_type text, effective_from date, effective_to date, annual_entitlement numeric, allow_negative boolean default false, year_start_month smallint default 1);
    insert into wfo.wfo_leave_policy (organization_id, leave_type_id, country_id, effective_from, annual_entitlement) values (181, '${AL}', 1, '2026-01-01', 15), (181, '${AL}', 2, '2026-01-01', 12);
    create table wfo.wfo_leave_request (leave_request_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, leave_type_id uuid, leave_year integer, days numeric, status text default 'pending');
    create table wfo.wfo_leave_ledger (ledger_entry_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, leave_type_id uuid, leave_year integer, entry_type text, amount numeric, reason text, leave_request_id uuid, created_by uuid, created_at timestamptz default now());
    grant usage on schema wfo to authenticated, anon;
  `)
  for (const m of F64.matchAll(/create function (wfo\.fn_leave_(?:employee_country|balance_rows))[\s\S]*?\n\$f\$;/g)) await db.exec(m[0])
  return db
}
const year = new Date().getFullYear()
let db = await fresh()
await db.exec(`update wfo.wfo_leave_policy set effective_from = '${year}-01-01'`)
let e = await err(db, F); ok('file 66 applies after 64 and 65', !e, e && e.message)
if (e) process.exit(1)
await as(db, HR)
let r = await js(db, `wfo.fn_leave_admin_balances(${year})`)
ok('one row per active employee and active type (3 x 2 = 6)', !r.e && r.v.rows.length === 6, r.e && r.e.message)
const row = (emp, t) => r.v.rows.find((x) => x.employee_id === emp && x.leave_type_id === t)
ok('US employee: Annual 15 days, India employee 12 (the country comes from the legal entity)', row(EA, AL).available == 15 && row(EB, AL).available == 12 && row(EA, AL).legal_entity_code === 'US')
ok('an employee with no entity falls back to the organization country (US): 15', row(EC, AL).available == 15 && row(EC, AL).legal_entity_code === null)
ok('Sick leave has no policy: has_policy false, entitled 0 ("No policy applies")', row(EA, SL).has_policy === false && row(EA, SL).entitled == 0 && row(EA, SL).requires_approval === false)
await db.exec(`insert into wfo.wfo_leave_ledger (organization_id, employee_id, leave_type_id, leave_year, entry_type, amount, reason) values (181, '${EA}', '${AL}', ${year}, 'ENTITLEMENT', 20, null), (181, '${EA}', '${AL}', ${year}, 'USAGE', -4, null), (181, '${EA}', '${AL}', ${year}, 'ADJUSTMENT', 1, 'fix');
  insert into wfo.wfo_leave_request (organization_id, employee_id, leave_type_id, leave_year, days) values (181, '${EA}', '${AL}', ${year}, 2)`)
r = await js(db, `wfo.fn_leave_admin_balances(${year})`)
ok('a ledger ENTITLEMENT replaces the policy figure: entitled 21 (20 + 1 adjustment), used 4, pending 2, balance 17, available 15', row(EA, AL).entitled == 21 && row(EA, AL).used == 4 && row(EA, AL).pending == 2 && row(EA, AL).balance == 17 && row(EA, AL).available == 15, JSON.stringify(row(EA, AL)))
r = await js(db, `wfo.fn_leave_admin_balances(${year}, '${LE_IN}')`); ok('filter by legal entity: only the India employee (2 rows)', r.v.rows.length === 2 && r.v.rows.every((x) => x.employee_id === EB))
r = await js(db, `wfo.fn_leave_admin_balances(${year}, null, '${SL}')`); ok('filter by leave type', r.v.rows.length === 3 && r.v.rows.every((x) => x.leave_type_id === SL))
r = await js(db, `wfo.fn_leave_admin_balances(${year}, null, null, 'ravi')`); ok('search by name (case-insensitive)', r.v.rows.length === 2 && r.v.rows.every((x) => x.employee_id === EB))
r = await js(db, `wfo.fn_leave_admin_balances(${year}, null, null, 'e3')`); ok('search by employee number', r.v.rows.length === 2 && r.v.rows.every((x) => x.employee_id === EC))
r = await js(db, `wfo.fn_leave_admin_balances(${year}, null, null, 'nobody here')`); ok('no match: an empty list, not an error', !r.e && r.v.rows.length === 0)
r = await js(db, `wfo.fn_leave_admin_balances(1999)`); ok('a bad year is refused 22023', r.e && /year must be/.test(r.e.message))
// adjustments
await db.exec(`update wfo.wfo_leave_ledger set created_at = now() - interval '3 hours' where entry_type = 'ENTITLEMENT'; update wfo.wfo_leave_ledger set created_at = now() - interval '2 hours' where entry_type = 'USAGE'`)
let a = await js(db, `wfo.fn_leave_admin_adjustments(${year})`)
ok('adjustments: all 3 entries including USAGE, newest first (adjustment, usage, entitlement)', !a.e && a.v.total == 3 && a.v.rows.map((x) => x.entry_type).join() === 'ADJUSTMENT,USAGE,ENTITLEMENT', a.e ? a.e.message : JSON.stringify(a.v.rows.map((x) => x.entry_type)))
a = await js(db, `wfo.fn_leave_admin_adjustments(${year}, null, null, null, 1, 1)`); ok('limit and offset page the list: 1 row, the middle one, total still 3', a.v.rows.length === 1 && a.v.rows[0].entry_type === 'USAGE' && a.v.total == 3)
a = await js(db, `wfo.fn_leave_admin_adjustments(${year}, null, null, null, 100000, 0)`); ok('the limit is capped at 200 (no error)', !a.e)
a = await js(db, `wfo.fn_leave_admin_adjustments(${year}, '${LE_IN}')`); ok('filter by entity: the India employee has none -> empty, total 0', a.v.total == 0 && a.v.rows.length === 0)
a = await js(db, `wfo.fn_leave_admin_adjustments(${year}, null, null, '${EA}')`); ok('filter by employee', a.v.total == 3)
a = await js(db, `wfo.fn_leave_admin_adjustments(${year - 1})`); ok('another year: empty', a.v.total == 0 && a.v.rows.length === 0)
// privilege
await as(db, NOBODY); r = await js(db, `wfo.fn_leave_admin_balances(${year})`); a = await js(db, `wfo.fn_leave_admin_adjustments(${year})`)
ok('without READ on WFO_HR_LEAVE both are refused 42501', r.e && /Not authorized/.test(r.e.message) && a.e && /Not authorized/.test(a.e.message))
await as(db, HR)
ok('ACL: authenticated yes, anon no', (await val(db, `select has_function_privilege('authenticated', 'wfo.fn_leave_admin_balances(integer,uuid,uuid,text)', 'execute') and not has_function_privilege('anon', 'wfo.fn_leave_admin_balances(integer,uuid,uuid,text)', 'execute') and not has_function_privilege('anon', 'wfo.fn_leave_admin_adjustments(integer,uuid,uuid,uuid,integer,integer)', 'execute')`)) === true)
let verr = null
for (const [n, txt] of [['VERIFY', V], ['SNAPSHOT', S]]) for (const stmt of txt.split(/;\s*\n/).map((x) => x.trim()).filter((x) => /^(select|--)/im.test(x))) { try { await db.query(stmt) } catch (x) { verr = x; console.log(n, 'ERR', x.message) } }
ok('every VERIFY and SNAPSHOT statement runs', !verr)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
e = await err(db, R); ok('the rollback runs and drops both functions and the ledger row', !e && (await val(db, `select to_regprocedure('wfo.fn_leave_admin_balances(integer,uuid,uuid,text)') is null and to_regprocedure('wfo.fn_leave_admin_adjustments(integer,uuid,uuid,uuid,integer,integer)') is null`)) === true && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261112278000'`)) == 0, e && e.message)
e = await err(db, F); ok('file 66 applies again after the rollback', !e, e && e.message)
e = await err(await fresh({ withF65: false }), F); ok('preflight stops when file 65 is not applied', e && /file 65/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

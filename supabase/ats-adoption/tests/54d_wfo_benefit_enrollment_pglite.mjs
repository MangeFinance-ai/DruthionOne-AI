/* global process, console, URL */
// Local PGlite test for 54d_wfo_benefit_enrollment_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/54d_wfo_benefit_enrollment_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('54d_wfo_benefit_enrollment_PROPOSED.sql'), R = rd('rollbacks/54d_wfo_benefit_enrollment_PROPOSED_rollback.sql'), SNAP = rd('54d_wfo_benefit_enrollment_SNAPSHOT.sql'), VER = rd('54d_wfo_benefit_enrollment_VERIFY.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), ME = u(901), OTHER = u(902), E1 = u(1), E3 = u(3)
const as = async (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)
const save = async (db, emp, rep, p, who = HR) => { await as(db, who); return err(db, `select wfo.fn_benefit_enrollment_save('${emp}', ${rep ? `'${rep}'` : 'null'}, '${JSON.stringify(p).replace(/'/g, "''")}'::jsonb)`) }
const list = async (db, emp, hist = false, who = HR) => { await as(db, who); try { return JSON.parse(await val(db, `select wfo.fn_benefit_enrollments_list('${emp}', ${hist})::text`)) } catch (e) { return { error: e } } }
const good = { plan_name: 'Blue Shield PPO', benefit_type: 'health', coverage: 'Employee + family', employee_amount: 120.5, employer_amount: 400, currency_code: 'USD', how_paid: 'payroll_deduction', effective_from: '2026-01-01', notes: 'Open enrollment' }

async function fresh({ ledger = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${ledger ? `insert into supabase_migrations.schema_migrations values ('20261112232000', 'wfo_bank_tax_save_v2');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${HR}','WFO_HR_EMP_BENEFITS','READ'),('${HR}','WFO_HR_EMP_BENEFITS','CREATE'),('${HR}','WFO_HR_EMP_BENEFITS','UPDATE'),
      ('${ME}','WFO_MY_BENEFITS','READ'),('${OTHER}','WFO_MY_BENEFITS','READ');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$
      select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, auth_user_id uuid);
    insert into wfo.wfo_employee values ('${E1}', 181, '${ME}'), ('${u(2)}', 181, null), ('${E3}', 182, null);
    create function wfo.fn_wfo_is_own_employee(p_employee_id uuid) returns boolean language sql stable security definer as $$ select exists (select 1 from wfo.wfo_employee e where e.employee_id = p_employee_id and e.auth_user_id = auth.uid()) $$;
    grant usage on schema wfo to authenticated, anon;
  `)
  return db
}
let db = await fresh()
let e = await err(await fresh({ ledger: false }), F); ok('preflight stops when 54a is not applied', e && /file 54a/.test(e.message), e && e.message)
e = await err(db, F); ok('file 54d applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
const emp2 = u(2)
let l = await list(db, emp2); ok('empty list is {rows: []} (the "No enrollments yet." state)', Array.isArray(l.rows) && l.rows.length === 0, JSON.stringify(l))
e = await save(db, emp2, null, good); ok('HR adds an enrollment', !e, e && e.message)
l = await list(db, emp2); ok('it is listed as current and active-by-date', l.rows.length === 1 && l.rows[0].is_current === true && l.rows[0].plan_name === 'Blue Shield PPO' && l.rows[0].employee_amount === 120.5, JSON.stringify(l))
const first = l.rows[0].enrollment_id
e = await save(db, emp2, first, { ...good, employee_amount: 150, effective_from: '2026-07-01' }); ok('an edit adds a NEW row that names the old one', !e && (await val(db, `select count(*) from wfo.wfo_benefit_enrollment where employee_id = '${emp2}'`)) == 2, e && e.message)
l = await list(db, emp2); ok('only the new version is current; the old one is kept', l.rows.length === 1 && l.rows[0].employee_amount === 150 && l.rows[0].replaces_enrollment_id === first)
l = await list(db, emp2, true); ok('history lists both, the old one marked not current', l.rows.length === 2 && l.rows.filter((r) => !r.is_current).length === 1)
e = await save(db, emp2, first, good); ok('replacing the same row twice is refused', e && /already changed/.test(e.message), e && e.message)
e = await err(db, `update wfo.wfo_benefit_enrollment set plan_name = 'x'`); ok('UPDATE is refused by the trigger', e && /cannot be changed/.test(e.message))
e = await err(db, `delete from wfo.wfo_benefit_enrollment`); ok('DELETE is refused by the trigger', e && /cannot be changed/.test(e.message))
const second = (await list(db, emp2)).rows[0].enrollment_id
e = await save(db, emp2, second, { ...good, effective_from: '2026-07-01', effective_to: '2026-12-31' }); ok('ending a plan is a new row with an end date', !e && (await list(db, emp2)).rows[0].effective_to === '2026-12-31', e && e.message)
for (const [name, p, re] of [['no plan name', { ...good, plan_name: ' ' }, /plan name/], ['bad type', { ...good, benefit_type: 'gym' }, /benefit type/], ['no currency (never defaulted)', { ...good, currency_code: '' }, /currency/],
  ['bad how paid', { ...good, how_paid: 'cash' }, /how the employee amount/], ['no start', { ...good, effective_from: '' }, /starts/], ['negative amount', { ...good, employer_amount: -1 }, /negative/],
  ['end before start', { ...good, effective_to: '2025-12-31' }, /end date/], ['non-number', { ...good, employee_amount: 'abc' }, /numbers/]]) {
  e = await save(db, emp2, null, p); ok(`refused: ${name}`, e && re.test(e.message), e && e.message)
}
e = await save(db, E1, null, good, ME); ok('own record refused', e && /cannot change your own/.test(e.message), e && e.message)
e = await save(db, E3, null, good); ok('another organization refused (42501)', e && e.code === '42501')
e = await save(db, emp2, null, good, OTHER); ok('no privilege refused with the interface name', e && /permission on Benefit enrollments/.test(e.message))
e = await save(db, emp2, u(99), good); ok('an unknown row to replace is P0002', e && e.code === 'P0002', e && e.message)
l = await list(db, E1, false, ME); ok('a person with READ on My Benefits reads their own (empty: the read-only copy state)', Array.isArray(l.rows) && l.rows.length === 0, JSON.stringify(l))
l = await list(db, emp2, false, ME); ok('...but not another person\'s', l.error && /READ permission/.test(l.error.message))
l = await list(db, emp2, false, OTHER); ok('a user with only My Benefits READ cannot read others', l.error && /READ permission/.test(l.error.message))
await db.exec(`set role anon`); e = await err(db, `select wfo.fn_benefit_enrollments_list('${emp2}')`); ok('anon cannot run the list', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated; set test.uid='${HR}'`); e = await err(db, `select * from wfo.wfo_benefit_enrollment`); ok('authenticated cannot read the table directly', e && /permission denied/.test(e.message)); await db.exec('reset role')
let verr = null
for (const stmt of [...SNAP.split(/;\s*\n/), ...VER.split(/;\s*\n/)].map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^select/i.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('SQL ERR', x.message) } }
ok('every SNAPSHOT and VERIFY statement runs', !verr)
e = await err(db, R); ok('rollback refuses while rows exist', e && /BEN_ROLLBACK_DATA/.test(e.message))
const d2 = await fresh(); await err(d2, F)
e = await err(d2, R); ok('rollback runs on an empty table', !e && (await val(d2, `select to_regclass('wfo.wfo_benefit_enrollment') is null`)) === true && (await val(d2, `select count(*) from supabase_migrations.schema_migrations where version = '20261112233000'`)) == 0, e && e.message)
e = await err(d2, F); ok('apply after rollback works', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

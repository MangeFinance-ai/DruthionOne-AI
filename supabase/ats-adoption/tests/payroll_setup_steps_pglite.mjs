/* global process, console, URL */
// Local PGlite test for 20261113100000_payroll_setup_steps (PROPOSED, VERIFY, rollback). Supabase's own pieces (auth, the admin privilege resolver) are
// small stand-ins driven by a session table, so the test proves the file's own rules. NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/payroll_setup_steps_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const read = (f) => fs.readFileSync(A + f, 'utf8')
const FILE = read('20261113100000_payroll_setup_steps_PROPOSED.sql')
const RB = read('rollbacks/20261113100000_payroll_setup_steps_PROPOSED_rollback.sql')
const VERIFY = read('20261113100000_payroll_setup_steps_VERIFY.sql')

let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

const ADMIN = '00000000-0000-0000-0000-0000000000aa' // UPDATE + READ in 181
const VIEW = '00000000-0000-0000-0000-0000000000bb'  // READ only in 181
const OTHER = '00000000-0000-0000-0000-0000000000cc' // UPDATE + READ in 190

const db = new PGlite()
await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', ''), ('org', ''), ('pwd', 'no');
create function auth.uid() returns uuid language sql stable as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql stable as $$ select $1 is not null $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(v, '')::bigint from admin.session where k = 'org' $$;
create table admin.grant_stub (org bigint, uid uuid, code text, priv text);
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text default 'READ') returns boolean language sql stable security definer as $$
  select exists (select 1 from admin.grant_stub g where g.org = p_org and g.uid = auth.uid() and g.code = any (p_codes) and g.priv = p_priv) $$;
create table admin.organization (organization_id bigint primary key);
insert into admin.organization values (181), (190);
insert into admin.grant_stub values (181, '${ADMIN}', 'MFIN_PAYROLL_SETUP', 'READ'), (181, '${ADMIN}', 'MFIN_PAYROLL_SETUP', 'UPDATE'),
  (181, '${VIEW}', 'MFIN_PAYROLL_SETUP', 'READ'), (190, '${OTHER}', 'MFIN_PAYROLL_SETUP', 'READ'), (190, '${OTHER}', 'MFIN_PAYROLL_SETUP', 'UPDATE');
grant usage on schema wfo, admin, auth to authenticated, anon;
grant select on admin.session to authenticated;
grant execute on all functions in schema admin, auth to authenticated;
`)

const as = async (uid, org) => { await db.exec(`update admin.session set v = '${uid}' where k = 'uid'; update admin.session set v = '${org}' where k = 'org';`) }
// Run a statement as the authenticated role; returns the value, or the error's code and message.
async function call(sql) {
  try {
    await db.exec('set role authenticated')
    const r = await db.query(sql)
    return r.rows[0] ? Object.values(r.rows[0])[0] : null
  } catch (e) { return { code: e.code, message: e.message } } finally { await db.exec('reset role') }
}
const done = (list) => list.filter((s) => s.completed_at).map((s) => s.step_code)

await db.exec(FILE)
expect('ledger row written', (await db.query(`select name from supabase_migrations.schema_migrations where version = '20261113100000'`)).rows, [{ name: 'payroll_setup_steps' }])
const again = await db.exec(FILE).then(() => 'applied twice', async (e) => { await db.exec('rollback'); return e.message })
expect('applying twice is refused', /already exists; this file is already applied/.test(again), true)

await as(ADMIN, 181)
let list = await call(`select wfo.fn_wfo_payroll_setup_steps(181)`)
expect('ten steps in order, none complete', [list.length, list[0].step_code, list[9].step_code, done(list)], [10, 'company_logo', 'ledger_accounts', []])

let r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'payslip_template', true)`)
expect('step 2 cannot be completed before step 1', [r.code, /Mark "Company and logo" as complete first/.test(r.message)], ['23514', true])

r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'company_logo', true)`)
expect('step 1 completes', done(r), ['company_logo'])
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'company_logo', true)`)
expect('completing again changes nothing', done(r), ['company_logo'])
for (const s of ['payslip_template', 'pay_components', 'pay_calendar']) r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, '${s}', true)`)
expect('steps 1 to 4 complete', done(r), ['company_logo', 'payslip_template', 'pay_components', 'pay_calendar'])
expect('who and when are recorded', (await db.query(`select count(*)::int n from wfo.wfo_payroll_setup_step where completed_by_auth_user_id = '${ADMIN}'`)).rows[0].n, 4)

r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'payslip_template', false)`)
expect('reopening step 2 also reopens 3 and 4', done(r), ['company_logo'])

r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'payroll_magic', true)`)
expect('an unknown step is refused', [r.code, /no setup step called payroll_magic/.test(r.message)], ['23514', true])
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'company_logo', null)`)
expect('a null complete flag is refused', r.code, '23514')

await as(VIEW, 181)
expect('READ only can read', done(await call(`select wfo.fn_wfo_payroll_setup_steps(181)`)), ['company_logo'])
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'payslip_template', true)`)
expect('READ only cannot mark', [r.code, r.message], ['42501', 'You do not have UPDATE permission on Payroll setup.'])

await as(OTHER, 190)
r = await call(`select wfo.fn_wfo_payroll_setup_steps(181)`)
expect('another organization cannot read 181', r.code, '42501')
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'payslip_template', true)`)
expect('another organization cannot mark 181', r.code, '42501')
expect('190 has its own, empty list', done(await call(`select wfo.fn_wfo_payroll_setup_steps(190)`)), [])

await as('', '')
r = await call(`select wfo.fn_wfo_payroll_setup_steps(181)`)
expect('no session is refused', r.code, '28000')
await as(ADMIN, 181)
await db.exec(`update admin.session set v = 'yes' where k = 'pwd'`)
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(181, 'payslip_template', true)`)
expect('a session that must change its password is refused', r.code, '28000')
await db.exec(`update admin.session set v = 'no' where k = 'pwd'`)

r = await call(`select count(*) from wfo.wfo_payroll_setup_step`)
expect('the table cannot be read directly', r.code, '42501')
r = await call(`insert into wfo.wfo_payroll_setup_step (organization_id, step_code) values (181, 'tax_rules')`)
expect('the table cannot be written directly', r.code, '42501')
r = await call(`select * from wfo.fn_payroll_setup_step_codes()`)
expect('the internal step list is not callable', r.code, '42501')

const v = (await db.query(VERIFY)).rows[0]
expect('VERIFY all true', [v.ledger_row, v.rls_on, v.no_direct_read, v.set_fn_ok, v.read_fn_ok, v.steps_marked], [true, true, true, true, true, '181: 1'])

await db.exec(RB)
expect('rollback removes everything', (await db.query(`select to_regclass('wfo.wfo_payroll_setup_step') t, (select count(*)::int from supabase_migrations.schema_migrations) n`)).rows[0], { t: null, n: 0 })
const rbAgain = await db.exec(RB).then(() => 'ran', async (e) => { await db.exec('rollback'); return e.message })
expect('rollback twice is refused', /never applied/.test(rbAgain), true)
await db.exec(FILE)
expect('re-applies cleanly after rollback', (await db.query(`select count(*)::int n from supabase_migrations.schema_migrations where version = '20261113100000'`)).rows[0].n, 1)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

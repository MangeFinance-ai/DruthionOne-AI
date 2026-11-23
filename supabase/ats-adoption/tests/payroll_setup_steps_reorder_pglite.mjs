/* global process, console, URL */
// Local PGlite test for 20261113120000_payroll_setup_steps_reorder (PROPOSED, VERIFY, rollback), on top of 20261113100000_payroll_setup_steps.
// Starts from the state on 13 Nov 2026 (an organization with the first nine of ten steps marked complete). NOT run against a live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/payroll_setup_steps_reorder_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const read = (f) => fs.readFileSync(A + f, 'utf8')
const BASE = read('20261113100000_payroll_setup_steps_PROPOSED.sql')
const FILE = read('20261113120000_payroll_setup_steps_reorder_PROPOSED.sql')
const RB = read('rollbacks/20261113120000_payroll_setup_steps_reorder_PROPOSED_rollback.sql')
const VERIFY = read('20261113120000_payroll_setup_steps_reorder_VERIFY.sql')

let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const ADMIN = '00000000-0000-0000-0000-0000000000aa'

const db = new PGlite()
await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', '${ADMIN}'), ('org', '221'), ('pwd', 'no');
create function auth.uid() returns uuid language sql stable as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql stable as $$ select $1 is not null $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(v, '')::bigint from admin.session where k = 'org' $$;
create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql stable as $$ select true $$;
create table admin.organization (organization_id bigint primary key);
insert into admin.organization values (221), (230), (240);
grant usage on schema wfo, admin, auth to authenticated;
grant select on admin.session to authenticated;
grant execute on all functions in schema admin, auth to authenticated;
`)
await db.exec(BASE)
const OLD = ['company_logo', 'payslip_template', 'pay_components', 'pay_calendar', 'pay_groups', 'statutory_registrations', 'tax_rules', 'salary_bank_account', 'approvals_roles', 'ledger_accounts']
// 221: the owner's screenshot -- the first nine complete. 230: the first two. 240: the first nine AND ledger_accounts, i.e. all ten.
for (const c of OLD.slice(0, 9)) await db.exec(`insert into wfo.wfo_payroll_setup_step (organization_id, step_code) values (221, '${c}'), (240, '${c}')`)
await db.exec(`insert into wfo.wfo_payroll_setup_step (organization_id, step_code) values (230, 'company_logo'), (230, 'payslip_template'), (240, 'ledger_accounts')`)
const marked = async (org) => (await db.query(`select s.step_code from wfo.wfo_payroll_setup_step s join wfo.fn_payroll_setup_step_codes() c using (step_code) where organization_id = ${org} order by c.step_position`)).rows.map((r) => r.step_code)
async function call(sql) {
  try { await db.exec('set role authenticated'); const r = await db.query(sql); return r.rows[0] ? Object.values(r.rows[0])[0] : null }
  catch (e) { return { code: e.code, message: e.message } } finally { await db.exec('reset role') }
}

await db.exec(FILE)
expect('ledger row written', (await db.query(`select name from supabase_migrations.schema_migrations where version = '20261113120000'`)).rows, [{ name: 'payroll_setup_steps_reorder' }])
expect('the eight steps in the new order', (await db.query(`select step_code, title from wfo.fn_payroll_setup_step_codes() order by step_position`)).rows.map((r) => `${r.step_code}:${r.title}`), [
  'company_logo:Company and logo', 'ledger_accounts:Ledger accounts', 'pay_components:Pay components', 'pay_calendar:Pay calendar', 'pay_groups:Pay groups',
  'statutory_registrations:Taxes and statutory', 'salary_bank_account:Salary bank account', 'approvals_roles:Approvals and roles'])
expect('221 (nine done, ledger not): only Company and logo stays complete; 3 to 8 reopen', await marked(221), ['company_logo'])
expect('230 (logo and template done): Company and logo stays complete', await marked(230), ['company_logo'])
expect('240 (all ten done): the six kept steps plus ledger and logo all stay complete', await marked(240),
  ['company_logo', 'ledger_accounts', 'pay_components', 'pay_calendar', 'pay_groups', 'statutory_registrations', 'salary_bank_account', 'approvals_roles'])
expect('no payslip_template or tax_rules row is left', (await db.query(`select count(*)::int n from wfo.wfo_payroll_setup_step where step_code in ('payslip_template', 'tax_rules')`)).rows[0].n, 0)
const bad = await db.exec(`insert into wfo.wfo_payroll_setup_step (organization_id, step_code) values (221, 'tax_rules')`).then(() => 'inserted', (e) => e.code)
expect('a removed step code can no longer be stored', bad, '23514')
const again = await db.exec(FILE).then(() => 'ran', async (e) => { await db.exec('rollback'); return e.message })
expect('applying twice is refused', /already applied/.test(again), true)

let list = await call(`select wfo.fn_wfo_payroll_setup_steps(221)`)
expect('the screen reads eight steps', [list.length, list[1].step_code, list[5].step_code], [8, 'ledger_accounts', 'statutory_registrations'])
let r = await call(`select wfo.fn_wfo_set_payroll_setup_step(221, 'pay_components', true)`)
expect('Pay components cannot be completed before Ledger accounts', [r.code, /Mark "Ledger accounts" as complete first/.test(r.message)], ['23514', true])
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(221, 'ledger_accounts', true)`)
expect('Ledger accounts completes as step 2', r.filter((s) => s.completed_at).map((s) => s.step_code), ['company_logo', 'ledger_accounts'])
r = await call(`select wfo.fn_wfo_set_payroll_setup_step(221, 'payslip_template', true)`)
expect('the removed step is unknown', r.code, '23514')

const v = (await db.query(VERIFY)).rows[0]
expect('VERIFY', [v.ledger_row, Number(v.steps), v.step_2, v.old_steps_gone], [true, 8, 'ledger_accounts', true])

await db.exec(RB)
expect('rollback restores the ten steps exactly', (await db.query(`select md5(prosrc) m from pg_proc where oid = 'wfo.fn_payroll_setup_step_codes()'::regprocedure`)).rows[0].m, '165cacefea861cf65ed8f1750dd68904')
expect('after rollback 221 keeps only Company and logo (Payslip template is back and not complete)', await marked(221), ['company_logo'])
expect('rollback removes the ledger row', (await db.query(`select count(*)::int n from supabase_migrations.schema_migrations where version = '20261113120000'`)).rows[0].n, 0)
const rbAgain = await db.exec(RB).then(() => 'ran', async (e) => { await db.exec('rollback'); return e.message })
expect('rollback twice is refused', /never applied/.test(rbAgain), true)
await db.exec(FILE)
expect('re-applies cleanly after rollback', (await db.query(`select count(*)::int n from wfo.fn_payroll_setup_step_codes()`)).rows[0].n, 8)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

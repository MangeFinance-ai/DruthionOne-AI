/* global process, console, URL */
// Local PGlite test for 20261111091000_payroll_single_payslip_approver_PROPOSED.sql (and its rollback and VERIFY), against
// stand-ins with the live shapes. The starting function is the exact file-13 text (lines 761-803), whose md5 equals live.
// NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/payroll_single_payslip_approver_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const V = '20261111091000_payroll_single_payslip_approver'
const FORWARD = fs.readFileSync(A + `${V}_PROPOSED.sql`, 'utf8')
const ROLLBACK = fs.readFileSync(A + `rollbacks/${V}_PROPOSED_rollback.sql`, 'utf8')
const VERIFY = fs.readFileSync(A + `${V}_VERIFY.sql`, 'utf8')
const F13 = fs.readFileSync(A + '13_payroll_stage2_functions_PROPOSED.sql', 'utf8').split('\n')
const start = F13.findIndex((l) => l.startsWith('CREATE OR REPLACE FUNCTION wfo.fn_wfo_approve_payslip('))
const end = F13.findIndex((l, i) => i > start && l.startsWith('GRANT EXECUTE ON FUNCTION wfo.fn_wfo_approve_payslip('))
const ORIGINAL = F13.slice(start, end + 1).join('\n')
const LIVE_MD5 = '0c8d4bdf4e1359d479726279f679d43c'

let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const MAKER = '00000000-0000-0000-0000-0000000000aa'
const OTHER = '00000000-0000-0000-0000-0000000000bb'
const RUN = '10000000-0000-4000-8000-000000000001'

const db = new PGlite()
await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', '${MAKER}'), ('org', '181'), ('usable', 'yes');
create function auth.uid() returns uuid language sql as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select $1 is not null $$;
create function admin.fn_session_account_usable() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'usable' $$;
create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
create function admin.fn_caller_organization_id() returns bigint language sql as $$ select v::bigint from admin.session where k = 'org' $$;
create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select true $$;
create table admin.role (role_id int primary key, role_code text, status boolean default true);
create table admin.user_role (auth_user_id uuid, role_id int, organization_id bigint, status boolean default true);
insert into admin.role values (13, 'ORG_ADMIN', true), (40, 'MFIN_ADMIN', true);
create table wfo.wfo_payroll_run (run_id uuid primary key, run_by_auth_user_id uuid);
create table wfo.wfo_payslip (payslip_id uuid primary key, organization_id bigint, status text, run_id uuid, approved_by_auth_user_id uuid, approved_at timestamptz);
create function wfo.fn_payroll_run_roll_status(uuid) returns void language sql as $$ select $$;
`)
await db.exec(ORIGINAL)
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const md5 = async () => (await db.query(`select md5(prosrc) m from pg_proc where oid = 'wfo.fn_wfo_approve_payslip(uuid)'::regprocedure`)).rows[0].m
const seed = (n) => db.exec(`delete from wfo.wfo_payslip; delete from wfo.wfo_payroll_run;
  insert into wfo.wfo_payroll_run values ('${RUN}', '${MAKER}');
  ${Array.from({ length: n }, (_, i) => `insert into wfo.wfo_payslip values ('20000000-0000-4000-8000-00000000000${i + 1}', 181, 'draft', '${RUN}');`).join('\n')}`)
const approve = async (i) => { try { await db.query(`select wfo.fn_wfo_approve_payslip('20000000-0000-4000-8000-00000000000${i}')`); return 'ok' } catch (e) { return e.code } }
const who = (uid) => db.exec(`update admin.session set v = '${uid}' where k = 'uid'`)

expect('stand-in starts as the exact live text (md5)', await md5(), LIVE_MD5)

// Before: an organization admin who generated the run is refused one payslip at a time.
await db.exec(`insert into admin.user_role values ('${MAKER}', 13, 181, true)`)
await seed(3)
expect('before: generator who is ORG_ADMIN is refused', await approve(1), '42501')

// Drift guard.
await db.exec(`comment on function wfo.fn_wfo_approve_payslip(uuid) is 'x'`) // comments do not change prosrc
const drifted = FORWARD.replaceAll(LIVE_MD5, 'ffffffffffffffffffffffffffffffff')
expect('drift: a different md5 refuses', /PAYROLL_SINGLE_APPROVER_DRIFT/.test((await run(drifted)) || ''), true)
expect('drift: function unchanged', await md5(), LIVE_MD5)

// Apply.
expect('apply: no error', await run(FORWARD), null)
expect('apply again: refused by the ledger row', /already applied/.test((await run(FORWARD)) || ''), true)
const v = (await db.query(VERIFY)).rows[0]
expect('verify', [v.org_admin_exception, v.security_definer, v.authenticated_exec, v.anon_exec, v.public_exec, v.ledger_row, v.md5 !== LIVE_MD5], [true, true, true, false, false, true, true])

await seed(3)
expect('after: generator who is ORG_ADMIN here may approve one payslip', await approve(1), 'ok')
await db.exec(`delete from admin.user_role`)
await db.exec(`insert into admin.user_role values ('${MAKER}', 40, 181, true)`)
expect('after: generator with MFIN_ADMIN only is still refused', await approve(2), '42501')
await db.exec(`insert into admin.user_role values ('${MAKER}', 13, 999, true)`)
expect('after: generator who is ORG_ADMIN elsewhere is still refused', await approve(2), '42501')
await db.exec(`insert into admin.user_role values ('${MAKER}', 13, 181, true)`)
await db.exec(`update admin.session set v = 'no' where k = 'usable'`)
expect('after: generator ORG_ADMIN with an unusable account is refused', await approve(2), '42501')
await db.exec(`update admin.session set v = 'yes' where k = 'usable'`)
await who(OTHER)
expect('after: someone else may approve, as before', await approve(3), 'ok')
expect('after: an approved payslip still cannot be approved again', await approve(3), '23514')

// Rollback.
expect('rollback: no error', await run(ROLLBACK), null)
expect('rollback: exact file-13 text restored (md5)', await md5(), LIVE_MD5)
await who(MAKER); await seed(1)
expect('rollback: generator who is ORG_ADMIN is refused again', await approve(1), '42501')
expect('rollback twice: refused', /ROLLBACK_DRIFT/.test((await run(ROLLBACK)) || ''), true)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

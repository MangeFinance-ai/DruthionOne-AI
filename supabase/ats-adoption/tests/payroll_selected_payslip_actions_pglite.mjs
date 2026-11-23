/* global process, console, URL */
// Local PGlite test for 20261111090000_payroll_selected_payslip_actions_PROPOSED.sql (and its rollback and VERIFY), against
// stand-ins with the live shapes. NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/payroll_selected_payslip_actions_pglite.mjs
// wfo.fn_payroll_run_roll_status is the file-13 text; wfo.fn_payslip_publish_core is a stand-in that only flips the status.
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD = fs.readFileSync(A + '20261111090000_payroll_selected_payslip_actions_PROPOSED.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/20261111090000_payroll_selected_payslip_actions_PROPOSED_rollback.sql', 'utf8')
const VERIFY = fs.readFileSync(A + '20261111090000_payroll_selected_payslip_actions_VERIFY.sql', 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

const MAKER = '00000000-0000-0000-0000-0000000000aa'
const CHECKER = '00000000-0000-0000-0000-0000000000bb'
const RUN = '10000000-0000-4000-8000-000000000001'
const RUN2 = '10000000-0000-4000-8000-000000000002'
const S = (n) => `20000000-0000-4000-8000-00000000000${n}`

const SETUP = `
create role authenticated; create role anon;
create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', '${CHECKER}'), ('org', '181'), ('priv', 'APPROVE,PUBLISH'), ('pwd', 'no'), ('usable', 'yes');
create function auth.uid() returns uuid language sql as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select $1 is not null $$;
create function admin.fn_session_account_usable() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'usable' $$;
create function admin.fn_session_must_change_password() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_caller_organization_id() returns bigint language sql as $$ select v::bigint from admin.session where k = 'org' $$;
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text) returns boolean language sql as $$
  select p_priv = any (string_to_array(v, ',')) and 'MFIN_MONTHLY_PAYROLL' = any (p_codes) from admin.session where k = 'priv' $$;
create table admin.role (role_id int primary key, role_code text, status boolean default true);
create table admin.user_role (auth_user_id uuid, role_id int, organization_id bigint, status boolean default true);
insert into admin.role values (13, 'ORG_ADMIN', true), (40, 'MFIN_ADMIN', true);
create table wfo.wfo_payroll_run (run_id uuid primary key, organization_id bigint, status text, run_by_auth_user_id uuid,
  approved_at timestamptz, approved_by_auth_user_id uuid, published_at timestamptz, published_by_auth_user_id uuid, updated_at timestamptz);
create table wfo.wfo_payslip (payslip_id uuid primary key, run_id uuid, organization_id bigint, status text,
  approved_by_auth_user_id uuid, approved_at timestamptz, published_at timestamptz);
CREATE OR REPLACE FUNCTION wfo.fn_payroll_run_roll_status(p_run_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_status text;
  v_total  integer;
  v_draft  integer;
  v_pub    integer;
begin
  select status into v_status from wfo.wfo_payroll_run where run_id = p_run_id;
  if v_status is null or v_status not in ('draft', 'processing') then return; end if;
  select count(*), count(*) filter (where status = 'draft'), count(*) filter (where status = 'published')
    into v_total, v_draft, v_pub
  from wfo.wfo_payslip where run_id = p_run_id;
  if v_total = 0 then return; end if;
  if v_pub = v_total then
    update wfo.wfo_payroll_run
    set status = 'processed', published_at = coalesce(published_at, now()),
        published_by_auth_user_id = coalesce(published_by_auth_user_id, auth.uid()), updated_at = now()
    where run_id = p_run_id;
  elsif v_draft = 0 then
    update wfo.wfo_payroll_run
    set status = 'processing', approved_at = coalesce(approved_at, now()),
        approved_by_auth_user_id = coalesce(approved_by_auth_user_id, auth.uid()), updated_at = now()
    where run_id = p_run_id;
  end if;
end;
$function$;
create function wfo.fn_payslip_publish_core(p_payslip_id uuid) returns wfo.wfo_payslip language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $$
declare v wfo.wfo_payslip; begin update wfo.wfo_payslip set status = 'published', published_at = now() where payslip_id = p_payslip_id returning * into v; return v; end $$;
revoke all on function wfo.fn_payslip_publish_core(uuid) from public, anon, authenticated;
`
const SEED = `
delete from wfo.wfo_payslip; delete from wfo.wfo_payroll_run; delete from admin.user_role;
update admin.session set v = '${CHECKER}' where k = 'uid'; update admin.session set v = '181' where k = 'org';
update admin.session set v = 'APPROVE,PUBLISH' where k = 'priv'; update admin.session set v = 'no' where k = 'pwd';
insert into wfo.wfo_payroll_run (run_id, organization_id, status, run_by_auth_user_id) values
  ('${RUN}', 181, 'draft', '${MAKER}'), ('${RUN2}', 181, 'draft', '${MAKER}');
insert into wfo.wfo_payslip (payslip_id, run_id, organization_id, status) values
  ('${S(1)}', '${RUN}', 181, 'draft'), ('${S(2)}', '${RUN}', 181, 'draft'), ('${S(3)}', '${RUN}', 181, 'draft'),
  ('${S(9)}', '${RUN2}', 181, 'draft');
`

const db = new PGlite()
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const call = async (fn, ids, runId = RUN) => {
  try { return { ok: (await db.query(`select wfo.${fn}($1::uuid, $2::uuid[]) as r`, [runId, ids])).rows[0].r } }
  catch (e) { return { err: String(e.message), code: e.code } }
}
const statuses = async () => (await db.query(`select status from wfo.wfo_payslip where run_id = '${RUN}' order by payslip_id`)).rows.map((r) => r.status)
const runStatus = async (id = RUN) => (await db.query(`select status from wfo.wfo_payroll_run where run_id = '${id}'`)).rows[0].status
const setSession = (k, v) => db.exec(`update admin.session set v = '${v}' where k = '${k}'`)

await db.exec(SETUP)

// Preflight: a missing dependency refuses and changes nothing.
await db.exec('drop function admin.fn_session_account_usable()')
expect('preflight: missing dependency refused', /PAYROLL_SELECTED_ACTIONS_DRIFT/.test((await run(FORWARD)) || ''), true)
expect('preflight: nothing created', (await db.query(`select to_regprocedure('wfo.fn_wfo_approve_payslips(uuid, uuid[])') is null as n`)).rows[0].n, true)
await db.exec(`create function admin.fn_session_account_usable() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'usable' $$`)

// Apply.
expect('apply: no error', await run(FORWARD), null)
expect('apply again: refused by the ledger row', /already applied/.test((await run(FORWARD)) || ''), true)
const v = (await db.query(VERIFY)).rows
expect('verify: 3 rows', v.length, 3)
expect('verify: approve and publish callable by authenticated only', v.filter((r) => /payslips\(/.test(r.fn)).map((r) => [r.authenticated_exec, r.anon_exec, r.public_exec, r.security_definer]), [[true, false, false, true], [true, false, false, true]])
expect('verify: helper not client-callable', v.filter((r) => /check/.test(r.fn)).map((r) => [r.authenticated_exec, r.anon_exec, r.public_exec]), [[false, false, false]])
expect('verify: ledger row', v.every((r) => r.ledger_row), true)

// Approve a subset as a second person.
await db.exec(SEED)
let r = await call('fn_wfo_approve_payslips', [S(1), S(2)])
expect('approve 2 of 3: changed 2, run stays draft', [r.ok?.changed, r.ok?.run_status], [2, 'draft'])
expect('approve 2 of 3: statuses', await statuses(), ['approved', 'approved', 'draft'])
r = await call('fn_wfo_approve_payslips', [S(3)])
expect('approve the last: run becomes processing', [r.ok?.changed, r.ok?.run_status], [1, 'processing'])

// Refusals change nothing.
await db.exec(SEED)
r = await call('fn_wfo_approve_payslips', [S(1), S(9)])
expect('a payslip of another run: refused P0002', r.code, 'P0002')
expect('a payslip of another run: nothing changed', await statuses(), ['draft', 'draft', 'draft'])
expect('empty selection refused', (await call('fn_wfo_approve_payslips', [])).code, '23514')
expect('duplicate ids refused', (await call('fn_wfo_approve_payslips', [S(1), S(1)])).code, '23514')
expect('null id refused', (await call('fn_wfo_approve_payslips', [S(1), null])).code, '23514')
expect('unknown run refused', (await call('fn_wfo_approve_payslips', [S(1)], '10000000-0000-4000-8000-0000000000ff')).code, 'P0002')
await call('fn_wfo_approve_payslips', [S(1)])
r = await call('fn_wfo_approve_payslips', [S(1), S(2)])
expect('approving an already approved payslip: refused 23514', r.code, '23514')
expect('…and S(2) stays draft (all or nothing)', await statuses(), ['approved', 'draft', 'draft'])

// Session, organization and privilege.
await db.exec(SEED)
await setSession('priv', 'PUBLISH')
expect('no APPROVE privilege: 42501', (await call('fn_wfo_approve_payslips', [S(1)])).code, '42501')
await setSession('priv', 'APPROVE,PUBLISH'); await setSession('org', '999')
expect('other organization: 42501', (await call('fn_wfo_approve_payslips', [S(1)])).code, '42501')
await setSession('org', '181'); await setSession('pwd', 'yes')
expect('forced password change: 28000', (await call('fn_wfo_approve_payslips', [S(1)])).code, '28000')
await setSession('pwd', 'no'); await setSession('uid', '')
expect('no session: 28000', (await call('fn_wfo_approve_payslips', [S(1)])).code, '28000')
expect('refusals changed nothing', await statuses(), ['draft', 'draft', 'draft'])

// Maker-checker (file 33's rule).
await db.exec(SEED); await setSession('uid', MAKER)
r = await call('fn_wfo_approve_payslips', [S(1)])
expect('generator without ORG_ADMIN: refused 42501', [r.code, /someone else must approve/.test(r.err || '')], ['42501', true])
await db.exec(`insert into admin.user_role values ('${MAKER}', 40, 181, true)`)
expect('generator with MFIN_ADMIN only: still refused', (await call('fn_wfo_approve_payslips', [S(1)])).code, '42501')
await db.exec(`insert into admin.user_role values ('${MAKER}', 13, 999, true)`)
expect('generator who is ORG_ADMIN of another organization: still refused', (await call('fn_wfo_approve_payslips', [S(1)])).code, '42501')
await db.exec(`insert into admin.user_role values ('${MAKER}', 13, 181, true)`)
await setSession('usable', 'no')
expect('generator ORG_ADMIN with an unusable account: refused', (await call('fn_wfo_approve_payslips', [S(1)])).code, '42501')
await setSession('usable', 'yes')
r = await call('fn_wfo_approve_payslips', [S(1)])
expect('generator who is ORG_ADMIN here: allowed', r.ok?.changed, 1)

// Publish.
await db.exec(SEED)
await call('fn_wfo_approve_payslips', [S(1), S(2)])
r = await call('fn_wfo_publish_payslips', [S(1), S(3)])
expect('publishing a draft payslip: refused 23514, nothing changed', [r.code, await statuses()], ['23514', ['approved', 'approved', 'draft']])
await setSession('priv', 'APPROVE')
expect('no PUBLISH privilege: 42501', (await call('fn_wfo_publish_payslips', [S(1)])).code, '42501')
await setSession('priv', 'APPROVE,PUBLISH')
r = await call('fn_wfo_publish_payslips', [S(1)])
expect('publish 1 approved while another is draft: published, run stays draft', [r.ok?.changed, r.ok?.run_status, await statuses()], [1, 'draft', ['published', 'approved', 'draft']])
await call('fn_wfo_approve_payslips', [S(3)])
expect('after the last approval: processing', await runStatus(), 'processing')
r = await call('fn_wfo_publish_payslips', [S(2), S(3)])
expect('publish the rest: processed', [r.ok?.changed, r.ok?.run_status], [2, 'processed'])
expect('processed run: approve refused', (await call('fn_wfo_approve_payslips', [S(1)])).code, '23514')
expect('processed run: publish refused', (await call('fn_wfo_publish_payslips', [S(1)])).code, '23514')

// Rollback.
expect('rollback: no error', await run(ROLLBACK), null)
expect('rollback: functions gone', (await db.query(`select to_regprocedure('wfo.fn_wfo_approve_payslips(uuid, uuid[])') is null and to_regprocedure('wfo.fn_wfo_publish_payslips(uuid, uuid[])') is null as gone`)).rows[0].gone, true)
expect('rollback: data untouched', await statuses(), ['published', 'published', 'published'])
expect('rollback twice: refused', /ROLLBACK_DRIFT/.test((await run(ROLLBACK)) || ''), true)
expect('re-apply after rollback: no error', await run(FORWARD), null)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

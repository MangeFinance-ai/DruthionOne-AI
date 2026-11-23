/* global process, console, URL */
// PGlite test for 68_employee_project_policies_PROPOSED.sql on a STAND-IN table with the live policy texts (read 11 Nov).
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('68_employee_project_policies_PROPOSED.sql'), R = rd('rollbacks/68_employee_project_policies_PROPOSED_rollback.sql'), V = rd('68_employee_project_policies_VERIFY.sql'), S = rd('68_employee_project_policies_SNAPSHOT.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const val = async (db, s) => Object.values((await db.query(s)).rows[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
async function fresh() {
  const db = new PGlite()
  await db.exec(`create role authenticated; create role anon; create schema admin; create schema wfo; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    create function auth_uid() returns text language sql as $$ select current_setting('test.who', true) $$;
    create table admin.application_interface (interface_code text, status boolean default true); insert into admin.application_interface (interface_code) values ('WFO_RES_ASSIGNMENT'), ('WFO_HR_EMPLOYEE');
    create table admin.grants (who text, iface text, priv text);
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql stable as $$ select exists (select 1 from admin.grants g where g.who = current_setting('test.who', true) and g.iface = any($2) and g.priv = $3) $$;
    create table wfo.wfo_employee_project (employee_project_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, project_id uuid, start_date date);
    alter table wfo.wfo_employee_project enable row level security;
    create policy active_organization_only on wfo.wfo_employee_project as restrictive using (organization_id = 181) with check (organization_id = 181);
    create policy wfo_employee_project_select on wfo.wfo_employee_project for select using (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMPLOYEE'::text], 'READ'::text));
    create policy wfo_employee_project_insert on wfo.wfo_employee_project for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMPLOYEE'::text], 'CREATE'::text));
    create policy wfo_employee_project_update on wfo.wfo_employee_project for update using (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMPLOYEE'::text], 'UPDATE'::text)) with check (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMPLOYEE'::text], 'UPDATE'::text));
    create policy wfo_employee_project_delete on wfo.wfo_employee_project for delete using (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY['WFO_HR_EMPLOYEE'::text], 'DELETE'::text));
    insert into admin.grants values ('res','WFO_RES_ASSIGNMENT','READ'),('res','WFO_RES_ASSIGNMENT','CREATE'),('res','WFO_RES_ASSIGNMENT','UPDATE'),('res','WFO_RES_ASSIGNMENT','DELETE'),('hr','WFO_HR_EMPLOYEE','READ'),('hr','WFO_HR_EMPLOYEE','CREATE'),('none','WFO_MY_PROFILE','READ');
    grant usage on schema wfo, admin to authenticated; grant all on wfo.wfo_employee_project to authenticated; grant select on admin.grants to authenticated; grant execute on all functions in schema admin to authenticated;`)
  return db
}
const as = async (db, who, sql) => { await db.exec(`set test.who='${who}'; set role authenticated`); try { return await sql() } finally { await db.exec('reset role') } }
const ins = (db) => err(db, `insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, start_date) values (181, '${u(1)}', '${u(2)}', '2026-01-01')`)
let db = await fresh()
let r = await as(db, 'res', () => ins(db)); ok('BEFORE: a user with only WFO_RES_ASSIGNMENT is refused by RLS (the defect)', r && /row-level security/.test(r.message), r && r.message)
let e = await err(db, F); ok('file 68 applies', !e, e && e.message); if (e) process.exit(1)
r = await as(db, 'res', () => ins(db)); ok('AFTER: the same user can insert', !r, r && r.message)
ok('and read it', (await as(db, 'res', async () => (await db.query('select count(*) c from wfo.wfo_employee_project')).rows[0].c)) == 1)
r = await as(db, 'res', () => err(db, `update wfo.wfo_employee_project set start_date = '2026-02-01'`)); ok('and update and delete it', !r && !(await as(db, 'res', () => err(db, 'delete from wfo.wfo_employee_project'))))
await db.exec(`reset role`)
r = await as(db, 'hr', () => ins(db)); ok('a user with WFO_HR_EMPLOYEE still can (nobody loses access)', !r, r && r.message)
r = await as(db, 'none', () => ins(db)); ok('a user with neither is still refused (nothing widened)', r && /row-level security/.test(r.message))
ok('a user with neither reads nothing', (await as(db, 'none', async () => (await db.query('select count(*) c from wfo.wfo_employee_project')).rows[0].c)) == 0)
ok('the two other policies are untouched (the organization guard is still there)', (await val(db, `select count(*) from pg_policies where tablename = 'wfo_employee_project' and policyname = 'active_organization_only'`)) == 1)
let verr = null
for (const txt of [V, S]) for (const stmt of txt.split(/;\s*\n/).map((x) => x.trim()).filter((x) => /^(select|--)/im.test(x))) { try { await db.query(stmt) } catch (x) { verr = x } }
ok('every VERIFY and SNAPSHOT statement runs', !verr)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
e = await err(db, R); ok('the rollback restores the HR-only policies', !e && !(await as(db, 'hr', () => err(db, `select 1`))) && (await as(db, 'res', () => ins(db))) !== null, e && e.message)
e = await err(db, F); ok('file 68 applies again after the rollback', !e, e && e.message)
{ const x = await fresh(); await x.exec(`drop policy wfo_employee_project_delete on wfo.wfo_employee_project`); e = await err(x, F); ok('preflight stops when a policy is missing', e && /EMPPOL_DRIFT/.test(e.message), e && e.message) }
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

import fs from 'node:fs';
/* global process, console, URL */
// Local PGlite test for 41a_generator_entity_scoped_components_PROPOSED.sql and its rollback, on a STAND-IN schema that runs the LIVE function text (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/41a_generator_entity_scoped_components_pglite.mjs
import crypto from 'node:crypto';
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js');
const A = decodeURIComponent(new URL('../', import.meta.url).pathname).replace(/\/$/, '');
const FILE = fs.readFileSync(`${A}/41a_generator_entity_scoped_components_PROPOSED.sql`, 'utf8');
const ROLL = fs.readFileSync(`${A}/rollbacks/41a_generator_entity_scoped_components_PROPOSED_rollback.sql`, 'utf8');
const VERI = fs.readFileSync(`${A}/41a_generator_entity_scoped_components_VERIFY.sql`, 'utf8');
// The live text read from production on 11 Nov 2026 (md5 of its pg_get_functiondef 2a3de28fc966aeb49e4d9b2805532451).
const LIVE = fs.readFileSync(`${A}/LIVE-fn_wfo_generate_payroll_run-2026-11-11.sql`, 'utf8');
const MD_LIVE = crypto.createHash('md5').update(LIVE).digest('hex');
const MD_NEW = /if md5\(v_def\) <> '([0-9a-f]{32})'/.exec(FILE)[1];
let pass = 0, fail = 0;
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n); } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)); } };
const q = async (db, s) => (await db.query(s)).rows;
const val = async (db, s) => Object.values((await q(db, s))[0])[0];
const err = async (db, s) => { try { await db.exec(s); return null; } catch (e) { try { await db.exec('rollback'); } catch { /* no transaction was open */ } return e; } };
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;
const EA = u(901), EB = u(902);

async function fresh({ ledger41 = true, liveText = LIVE } = {}) {
  const db = new PGlite();
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
    grant usage on schema admin, wfo to anon, authenticated;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${ledger41 ? `insert into supabase_migrations.schema_migrations values ('20261112100000','currency_legal_entity_foundation');` : ''}
    create function auth.uid() returns uuid language sql as $$ select '${u(999)}'::uuid $$;
    create table admin.organization (organization_id bigint primary key, currency_code text);
    insert into admin.organization values (181, 'INR');
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select 181::bigint $$;
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select true $$;
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text, employment_status text, legal_entity_uuid uuid);
    create table wfo.wfo_employee_compensation (employee_id uuid, organization_id bigint, status boolean default true, effective_from date, effective_to date, compensation_type text, amount numeric);
    create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint, legal_entity_id bigint, legal_entity_uuid uuid, component_category text, component_type text, component_label text,
      description text, calculation_method text, percentage numeric, fixed_amount numeric, borne_by text, is_statutory boolean default false, statutory_code text, effective_from date, effective_to date, is_active boolean default true, display_order int);
    create table wfo.wfo_payroll_run (run_id uuid primary key default gen_random_uuid(), organization_id bigint, payroll_month date, period_start date, period_end date, status text, currency_code char(3), run_by_auth_user_id uuid,
      employee_count int, notes text, updated_at timestamptz, created_at timestamptz default now(), total_gross numeric, total_deductions numeric, total_net numeric);
    create table wfo.wfo_payslip (payslip_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, run_id uuid, period_start date, period_end date, currency_code char(3), status text,
      gross_pay numeric, total_deductions numeric, net_pay numeric, generated_at timestamptz);
    create table wfo.wfo_payslip_earning (earning_id uuid primary key default gen_random_uuid(), payslip_id uuid, organization_id bigint, config_id uuid, earning_type text, component_label text, description text, calculation_method text,
      base_amount numeric, percentage numeric, amount numeric, currency_code char(3), source text, display_order int, is_locked boolean);
    create table wfo.wfo_payslip_deduction (deduction_id uuid primary key default gen_random_uuid(), payslip_id uuid, organization_id bigint, config_id uuid, deduction_type text, component_label text, description text, calculation_method text,
      base_amount numeric, percentage numeric, amount numeric, currency_code char(3), borne_by text, show_on_payslip boolean, is_statutory boolean, statutory_code text, source text, display_order int, is_locked boolean);
    create function wfo.fn_payslip_recalc(p_payslip_id uuid) returns void language sql as $$
      update wfo.wfo_payslip p set gross_pay = coalesce((select sum(amount) from wfo.wfo_payslip_earning where payslip_id = p.payslip_id), 0),
        total_deductions = coalesce((select sum(amount) from wfo.wfo_payslip_deduction where payslip_id = p.payslip_id), 0) where payslip_id = p_payslip_id $$;
    insert into wfo.wfo_employee values ('${u(1)}',181,'E1','active','${EA}'), ('${u(2)}',181,'E2','active','${EB}'), ('${u(3)}',181,'E3','active', null);
    insert into wfo.wfo_employee_compensation select employee_id, 181, true, '2026-01-01', null, 'basic', 100 from wfo.wfo_employee;
    insert into wfo.wfo_payroll_component_config (organization_id, legal_entity_uuid, component_category, component_type, component_label, calculation_method, fixed_amount, effective_from, display_order) values
      (181, null, 'earning', 'allowance', 'Global allowance', 'fixed', 10, '2026-01-01', 1),
      (181, '${EA}', 'earning', 'allowance', 'A-only allowance', 'fixed', 20, '2026-01-01', 2),
      (181, '${EB}', 'earning', 'allowance', 'B-only allowance', 'fixed', 30, '2026-01-01', 3),
      (181, null, 'deduction', 'other', 'Global deduction', 'fixed', 1, '2026-01-01', 1),
      (181, '${EA}', 'deduction', 'other', 'A-only deduction', 'fixed', 2, '2026-01-01', 2);
    insert into wfo.wfo_payroll_component_config (organization_id, legal_entity_id, component_category, component_type, component_label, calculation_method, fixed_amount, effective_from, display_order) values
      (181, 7, 'earning', 'allowance', 'Old bigint-scoped (skipped as today)', 'fixed', 1000, '2026-01-01', 4);
  `);
  await db.exec(liveText.replace(/^CREATE OR REPLACE FUNCTION/, 'CREATE OR REPLACE FUNCTION'));
  await db.exec(`revoke all on function wfo.fn_wfo_generate_payroll_run(bigint,date) from public, anon; grant execute on function wfo.fn_wfo_generate_payroll_run(bigint,date) to authenticated;`);
  return db;
}
const gross = async (db) => Object.fromEntries((await q(db, `select e.employee_number, p.gross_pay::numeric as g, p.total_deductions::numeric as d from wfo.wfo_payslip p join wfo.wfo_employee e using (employee_id)`)).map((r) => [r.employee_number, [Number(r.g), Number(r.d)]]));

let db = await fresh();
ok('stand-in: the live dump creates a function whose pg_get_functiondef md5 equals the dump md5 (the drift guard compares like with like)', (await val(db, `select md5(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure))`)) === MD_LIVE);

// before: what the OLD function does with uuid-scoped rows (it applies them to everyone) and with a bigint-scoped row (skips it)
await db.query(`select * from wfo.fn_wfo_generate_payroll_run(181, '2026-11-01')`);
let g = await gross(db);
ok('BEFORE 41a: a uuid-scoped component leaks to every employee (E3, with no entity, gets 100+10+20+30)', JSON.stringify(g.E3) === JSON.stringify([160, 3]), JSON.stringify(g));
ok('BEFORE 41a: the old bigint-scoped component is skipped for everyone (no 1000 anywhere)', Object.values(g).every(([x]) => x < 1000));
await db.exec(`delete from wfo.wfo_payslip_earning; delete from wfo.wfo_payslip_deduction; delete from wfo.wfo_payslip; delete from wfo.wfo_payroll_run`);

let e = await err(db, FILE);
ok('41a applies on the live text', !e, e && e.message);
ok('the function body is the intended one (md5 = header/postcheck value)', (await val(db, `select md5(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure))`)) === MD_NEW);
ok('grants unchanged', (await val(db, `select has_function_privilege('authenticated','wfo.fn_wfo_generate_payroll_run(bigint,date)','execute') and not has_function_privilege('anon','wfo.fn_wfo_generate_payroll_run(bigint,date)','execute')`)));
await db.query(`select * from wfo.fn_wfo_generate_payroll_run(181, '2026-11-01')`);
g = await gross(db);
ok('AFTER: entity A employee gets global + A rows (100+10+20=130; deductions 1+2=3)', JSON.stringify(g.E1) === JSON.stringify([130, 3]), JSON.stringify(g));
ok('AFTER: entity B employee gets global + B rows (140; deductions 1)', JSON.stringify(g.E2) === JSON.stringify([140, 1]), JSON.stringify(g));
ok('AFTER: an employee with no entity gets only the global rows (110; deductions 1)', JSON.stringify(g.E3) === JSON.stringify([110, 1]), JSON.stringify(g));
ok('AFTER: the old bigint-scoped row is still skipped', Object.values(g).every(([x]) => x < 1000));
ok('the run itself is unchanged in shape (organization currency, draft)', (await val(db, `select btrim(currency_code) || '/' || status from wfo.wfo_payroll_run`)) === 'INR/draft');
let verr = null;
for (const stmt of VERI.split(/;\s*\n/).map((s) => s.trim()).filter((s) => /^(select|--)/im.test(s))) { try { await db.query(stmt); } catch (x) { verr = x; console.log('VERIFY ERR', x.message); } }
ok('every VERIFY statement runs', !verr);
e = await err(db, FILE); ok('re-applying is refused (ledger)', e && /C4A_DRIFT: ledger row 20261112105000/.test(e.message), e && e.message);

// rollback
await db.exec(`delete from wfo.wfo_payslip_earning; delete from wfo.wfo_payslip_deduction; delete from wfo.wfo_payslip; delete from wfo.wfo_payroll_run`);
await db.exec(`create or replace function wfo.fn_payslip_recalc(p_payslip_id uuid) returns void language sql as $$ select 1 $$`);
e = await err(db, ROLL); ok('rollback restores the live text (md5 = the original)', !e && (await val(db, `select md5(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure))`)) === MD_LIVE, e && e.message);
ok('rollback removed the ledger row and kept the grants', (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261112105000'`)) == 0 && (await val(db, `select has_function_privilege('authenticated','wfo.fn_wfo_generate_payroll_run(bigint,date)','execute')`)));
e = await err(db, ROLL); ok('a second rollback is refused (not applied)', e && /C4A_ROLLBACK_DRIFT: ledger row/.test(e.message));
// drift: someone hand-edited the live function before 41a
const db2 = await fresh({ liveText: LIVE.replace("raise exception 'That record is not in your active organization.'", "raise exception 'That record is not in YOUR active organization.'") });
e = await err(db2, FILE); ok('preflight stops when the live body differs from the dump', e && /C4A_DRIFT: the live function body is not the one/.test(e.message), e && e.message);
const db3 = await fresh({ ledger41: false });
e = await err(db3, FILE); ok('preflight stops when file 41 is not applied', e && /file 41/.test(e.message), e && e.message);
// rollback drift: the function was replaced after 41a
const db4 = await fresh(); await err(db4, FILE);
await db4.exec(`create or replace function wfo.fn_wfo_generate_payroll_run(p_organization_id bigint, p_payroll_month date) returns wfo.wfo_payroll_run language sql security definer set search_path to 'wfo', 'pg_temp' as $$ select * from wfo.wfo_payroll_run limit 1 $$`);
e = await err(db4, ROLL); ok('rollback refuses when the function was replaced again after 41a', e && /not the 41a body/.test(e.message), e && e.message);
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0);

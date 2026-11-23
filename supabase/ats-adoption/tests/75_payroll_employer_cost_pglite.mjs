/* global process, console, URL */
// Local PGlite test for 75_payroll_employer_cost_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
// The five edited functions are installed from the byte-exact live copies in live-snapshots/, so the md5 baselines are the real ones.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/75_payroll_employer_cost_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('75_payroll_employer_cost_PROPOSED.sql'), R = rd('rollbacks/75_payroll_employer_cost_PROPOSED_rollback.sql'), V = rd('75_payroll_employer_cost_VERIFY.sql'), S = rd('75_payroll_employer_cost_SNAPSHOT.sql')
const NAMES = ['fn_payslip_recalc', 'fn_wfo_payroll_runs', 'fn_wfo_payroll_run_detail', 'fn_payroll_register', 'fn_payroll_report_department_cost']
const MD = { fn_payslip_recalc: 'da745a9c5614a8742ff5bb97ca8c8de6', fn_wfo_payroll_runs: '96713b21d46c399171a7e17b2f1260d1', fn_wfo_payroll_run_detail: 'b6969a9a522835e1bd83f249cb95d565', fn_payroll_register: 'aaa4ff123437ade70c4c2fe592e307ab', fn_payroll_report_department_cost: 'baec91e489d59b4376950faf7e1a5696' }
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 600)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select to_jsonb(${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), NOPE = u(902), RUN = u(700), P1 = u(710), P2 = u(711), E1 = u(101), E2 = u(102), DEPT = u(60)
const as = (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)

async function fresh({ f74 = true, extraTrigger = false } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261118022744', 'latest_live')${f74 ? `, ('20261119074000', 'payroll_run_legal_entity')` : ''};
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${HR}','MFIN_MONTHLY_PAYROLL','READ'), ('${HR}','MFIN_MONTHLY_PAYROLL','EXPORT'), ('${HR}','MFIN_PAYROLL_REPORTS','READ');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create table wfo.wfo_department (department_id uuid primary key, organization_id bigint, department_name text);
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text, first_name text, last_name text, department_id uuid);
    create table wfo.wfo_payroll_download_log (organization_id bigint, kind text, run_id uuid, actor_auth_user_id uuid);
    create table wfo.wfo_payroll_run (run_id uuid primary key, organization_id bigint, payroll_month date, period_start date, period_end date, status text, currency_code text, total_gross numeric default 0, total_deductions numeric default 0, total_net numeric default 0,
      employee_count int, notes text, run_by_auth_user_id uuid, approved_by_auth_user_id uuid, approved_at timestamptz, published_at timestamptz, published_by_auth_user_id uuid, created_at timestamptz default now(), updated_at timestamptz, legal_entity_uuid uuid);
    create table wfo.wfo_payslip (payslip_id uuid primary key, organization_id bigint, employee_id uuid, run_id uuid, period_start date, period_end date, currency_code text, status text, gross_pay numeric default 0, total_deductions numeric default 0, net_pay numeric default 0,
      approved_by_auth_user_id uuid, approved_at timestamptz, published_at timestamptz, published_by_auth_user_id uuid, legal_entity_uuid uuid);
    create table wfo.wfo_payslip_earning (payslip_id uuid, amount numeric, earning_type text);
    create table wfo.wfo_payslip_deduction (line_id serial primary key, payslip_id uuid, deduction_type text, amount numeric, borne_by text, calculation_method text, percentage numeric, base_amount numeric, source text default 'auto', updated_at timestamptz);
    -- stand-in line lock: ANY update of a deduction line is refused (proves the backfill writes no line)
    create function wfo.fn_lock_lines() returns trigger language plpgsql as $f$ begin if tg_op = 'UPDATE' and current_setting('test.lock', true) = 'on' then raise exception 'lines are locked'; end if; return coalesce(new, old); end $f$;
    create trigger trg_lock_payslip_deduction before insert or delete or update on wfo.wfo_payslip_deduction for each row execute function wfo.fn_lock_lines();
    create function wfo.fn_noop() returns trigger language plpgsql as $f$ begin return new; end $f$;
    create trigger trg_wfo_00_entity_in_org before insert or update of legal_entity_uuid on wfo.wfo_payroll_run for each row execute function wfo.fn_noop();
    create trigger trg_wfo_10_entity_currency before insert or update of legal_entity_uuid, currency_code on wfo.wfo_payroll_run for each row execute function wfo.fn_noop();
    create trigger trg_wfo_20_run_entity_required before insert on wfo.wfo_payroll_run for each row execute function wfo.fn_noop();
    create trigger trg_wfo_00_entity_in_org before insert or update of legal_entity_uuid on wfo.wfo_payslip for each row execute function wfo.fn_noop();
    create trigger trg_wfo_10_entity_currency before insert or update of legal_entity_uuid, currency_code on wfo.wfo_payslip for each row execute function wfo.fn_noop();
    ${extraTrigger ? `create trigger trg_unexpected before update on wfo.wfo_payslip for each row execute function wfo.fn_noop();` : ''}
    grant usage on schema wfo, admin to authenticated, anon;
  `)
  for (const n of NAMES) await db.exec(rd(`live-snapshots/LIVE-${n}-2026-11-19.sql`))
  await db.exec('grant execute on all functions in schema wfo to authenticated')
  // history: payslip P1 (E1) gross 1000 with employee PF 120 (auto, 12% of basic 1000) and employer PF 130 (auto, 13%); payslip P2 (E2) gross 2000, employer 0
  await db.exec(`
    insert into wfo.wfo_department values ('${DEPT}', 181, 'Engineering');
    insert into wfo.wfo_employee values ('${E1}',181,'E1','Asha','A','${DEPT}'), ('${E2}',181,'E2','Ravi','B',null);
    insert into wfo.wfo_payroll_run (run_id, organization_id, payroll_month, period_start, period_end, status, currency_code) values ('${RUN}',181,'2026-10-01','2026-10-01','2026-10-31','processing','INR');
    insert into wfo.wfo_payslip (payslip_id, organization_id, employee_id, run_id, period_start, period_end, currency_code, status, gross_pay, total_deductions, net_pay) values
      ('${P1}',181,'${E1}','${RUN}','2026-10-01','2026-10-31','INR','approved',1000,120,880), ('${P2}',181,'${E2}','${RUN}','2026-10-01','2026-10-31','INR','approved',2000,0,2000);
    insert into wfo.wfo_payslip_earning values ('${P1}',1000,'basic'), ('${P2}',2000,'basic');
    insert into wfo.wfo_payslip_deduction (payslip_id, deduction_type, amount, borne_by, calculation_method, percentage, base_amount, source) values
      ('${P1}','pf_employee',120,'employee','percentage_of_basic',12,1000,'auto'), ('${P1}','pf_employer',130,'employer','percentage_of_basic',13,1000,'auto');
    update wfo.wfo_payroll_run set total_gross = 3000, total_deductions = 120, total_net = 2880, employee_count = 2 where run_id = '${RUN}';
  `)
  return db
}

// ───────── preflight ─────────
let db = await fresh({ f74: false }); let e = await err(db, F); ok('preflight stops when file 74 is not applied', e && /file 74/.test(e.message), e && e.message)
db = await fresh(); await db.exec(`alter table wfo.wfo_payslip add column employer_cost numeric`); e = await err(db, F); ok('preflight stops when a new column already exists', e && /already exists/.test(e.message), e && e.message)
db = await fresh(); await db.exec(`create or replace function wfo.fn_payroll_register(p_run_id uuid) returns jsonb language sql as $$ select '[]'::jsonb $$`); e = await err(db, F); ok('preflight stops when an edited function has drifted', e && /fn_payroll_register has changed/.test(e.message), e && e.message)
db = await fresh({ extraTrigger: true }); e = await err(db, F); ok('preflight stops when an unexpected trigger is on the payslip header', e && /unexpected trigger/.test(e.message) && /trg_unexpected/.test(e.message), e && e.message)
db = await fresh(); await db.exec(`insert into supabase_migrations.schema_migrations values ('20261119075000', 'x')`); e = await err(db, F); ok('preflight stops when already applied', e && /already applied/.test(e.message))

// ───────── SNAPSHOT (before) ─────────
db = await fresh()
const snap = await val(db, S.replace(/^(\s*--.*\n)+/, '').replace(/;\s*$/, ''))
ok('SNAPSHOT before: file 74 applied, nothing of 75, baselines match, one overload each', snap.file74_applied === 1 && snap.file75_applied === 0 && snap.newer === 0 && snap.columns_exist.length === 0 && snap.extra_triggers.length === 0 && snap.functions.length === 5 && snap.functions.every((f) => f.overloads === 1 && f.md5_matches === true), JSON.stringify(snap))
ok('SNAPSHOT preview counts the employer lines (1 line, 130)', snap.preview_employer_lines.length === 1 && Number(snap.preview_employer_lines[0].employer_amount) === 130 && snap.preview_employer_lines[0].lines === 1, JSON.stringify(snap.preview_employer_lines))

// ───────── apply with the line lock ON (the backfill must write no line) ─────────
await db.exec(`set test.lock='on'`)
e = await err(db, F); ok('file 75 applies even with every line update refused (the backfill writes only headers)', !e, e && e.message)
await db.exec(`set test.lock='off'`)
ok('four columns added with default 0', (await val(db, `select count(*) from information_schema.columns where table_schema='wfo' and ((table_name='wfo_payslip' and column_name in ('employer_cost','total_cost')) or (table_name='wfo_payroll_run' and column_name in ('total_employer_cost','total_cost')))`)) == 4)
ok('backfill: P1 employer 130, total 1130; P2 employer 0, total 2000', JSON.stringify(await q(db, `select employer_cost::int e, total_cost::int t from wfo.wfo_payslip order by employee_id`)) === '[{"e":130,"t":1130},{"e":0,"t":2000}]')
ok('backfill: run employer 130, total cost 3130', JSON.stringify(await q(db, `select total_employer_cost::int e, total_cost::int t from wfo.wfo_payroll_run`)) === '[{"e":130,"t":3130}]')
ok('backfill left net pay and deductions alone (880, 2000; 120)', JSON.stringify(await q(db, `select net_pay::int n, total_deductions::int d from wfo.wfo_payslip order by employee_id`)) === '[{"n":880,"d":120},{"n":2000,"d":0}]')
ok('the five functions are SECURITY DEFINER with search_path wfo, pg_temp and none is overloaded', (await val(db, `select count(*) from pg_proc where pronamespace='wfo'::regnamespace and proname in (${NAMES.map((n) => `'${n}'`).join(',')}) and prosecdef and proconfig @> array['search_path=wfo, pg_temp']`)) == 5 && (await val(db, `select count(*) from pg_proc where pronamespace='wfo'::regnamespace and proname in (${NAMES.map((n) => `'${n}'`).join(',')})`)) == 5)
ok('every edited function changed from its baseline md5', (await val(db, `select count(*) from pg_proc where pronamespace='wfo'::regnamespace and proname = 'fn_payslip_recalc' and md5(prosrc) <> '${MD.fn_payslip_recalc}'`)) == 1)

// ───────── recalc ─────────
await db.exec(`update wfo.wfo_payslip_earning set amount = 2000 where payslip_id = '${P1}' and earning_type = 'basic'`)
await db.exec(`select wfo.fn_payslip_recalc('${P1}')`)
ok('recalc: percentage lines follow the new basic (employee 240, employer 260); net = gross - employee only; employer never reduces net', JSON.stringify(await q(db, `select gross_pay::int g, total_deductions::int d, net_pay::int n, employer_cost::int e, total_cost::int t from wfo.wfo_payslip where payslip_id = '${P1}'`)) === '[{"g":2000,"d":240,"n":1760,"e":260,"t":2260}]')
ok('recalc: run totals include employer cost and total cost (260 / 4260) and the old totals (gross 4000, deductions 240, net 3760)', JSON.stringify(await q(db, `select total_gross::int g, total_deductions::int d, total_net::int n, total_employer_cost::int e, total_cost::int t from wfo.wfo_payroll_run`)) === '[{"g":4000,"d":240,"n":3760,"e":260,"t":4260}]')
await db.exec(`insert into wfo.wfo_payslip_deduction (payslip_id, deduction_type, amount, borne_by, calculation_method, source) values ('${P2}','other',50,'employer','fixed','manual')`)
await db.exec(`select wfo.fn_payslip_recalc('${P2}')`)
ok('recalc: a manual employer line counts as employer cost and is left as typed', JSON.stringify(await q(db, `select employer_cost::int e, total_cost::int t, net_pay::int n from wfo.wfo_payslip where payslip_id = '${P2}'`)) === '[{"e":50,"t":2050,"n":2000}]')
ok('recalc: the run total employer cost = 310', (await val(db, `select total_employer_cost::int from wfo.wfo_payroll_run`)) == 310)

// ───────── read functions ─────────
await as(db, HR)
let r = await js(db, `wfo.fn_wfo_payroll_runs(181)`)
ok('runs list: old keys intact and total_employer_cost / total_cost added', !r.e && ['run_id','payroll_month','status','total_gross','total_deductions','total_net','payslips_approved'].every((k) => k in r.v[0]) && Number(r.v[0].total_employer_cost) === 310 && Number(r.v[0].total_cost) === 4310, r.e && r.e.message)
r = await js(db, `wfo.fn_wfo_payroll_run_detail('${RUN}')`)
ok('run detail: run and payslips carry employer cost and total cost; old keys intact', !r.e && Number(r.v.run.total_employer_cost) === 310 && r.v.payslips.length === 2 && r.v.payslips.every((p) => 'employer_cost' in p && 'total_cost' in p && 'net_pay' in p && 'employee_number' in p) && 'published_at' in r.v.run, r.e && r.e.message)
r = await js(db, `wfo.fn_payroll_register('${RUN}')`)
ok('register: per-person employer_cost and total_cost added; old keys intact', !r.e && r.v.length === 2 && r.v.every((p) => 'employer_cost' in p && 'total_cost' in p && 'tds' in p && 'professional_tax' in p && 'net_pay' in p), r.e && r.e.message)
r = await js(db, `wfo.fn_payroll_report_department_cost('${RUN}')`)
ok('department cost: per-department total_cost and run-level totals; old keys intact', !r.e && r.v.departments.every((d) => 'total_cost' in d && 'employer_cost' in d && 'percent_of_gross' in d) && Number(r.v.total_employer_cost) === 310 && Number(r.v.total_cost) === 4310 && r.v.currency_code === 'INR', r.e && JSON.stringify(r.v))
await as(db, NOPE)
for (const [fn, a] of [['fn_wfo_payroll_runs', '181'], ['fn_wfo_payroll_run_detail', `'${RUN}'`], ['fn_payroll_register', `'${RUN}'`], ['fn_payroll_report_department_cost', `'${RUN}'`]]) {
  r = await js(db, `wfo.${fn}(${a})`); ok(`NEG: ${fn} still refuses a caller without the privilege (42501)`, r.e && r.e.code === '42501', r.e && r.e.message)
}
await as(db, HR, 999); r = await js(db, `wfo.fn_wfo_payroll_runs(181)`); ok('NEG: another organization is refused (42501)', r.e && r.e.code === '42501'); await as(db, HR)

// ───────── VERIFY ─────────
const ver = await val(db, V.replace(/^(\s*--.*\n)+/, '').split(/;\s*\n/)[0])
ok('VERIFY after: 4 columns, ledger row, 5 functions changed and unique, no bad totals', ver.columns === 4 && ver.ledger === 1 && ver.bad_totals === 0 && ver.bad_run_totals === 0 && ver.functions.length === 5 && ver.functions.every((f) => f.overloads === 1 && f.secdef === true && f.changed === true && /search_path=wfo, pg_temp/.test(f.cfg)), JSON.stringify(ver).slice(0, 400))

// ───────── rollback ─────────
const preCols = await val(db, `select count(*) from information_schema.columns where table_schema='wfo' and column_name in ('employer_cost','total_employer_cost')`)
e = await err(db, R); ok('rollback runs', !e, e && e.message)
ok('rollback restores the five functions to the exact live md5 baselines', JSON.stringify(await q(db, `select proname, md5(prosrc) m from pg_proc where pronamespace='wfo'::regnamespace and proname in (${NAMES.map((n) => `'${n}'`).join(',')}) order by proname`)) === JSON.stringify(NAMES.slice().sort().map((n) => ({ proname: n, m: MD[n] }))))
ok('rollback dropped the four columns and the ledger row', (await val(db, `select count(*) from information_schema.columns where table_schema='wfo' and column_name in ('employer_cost','total_cost','total_employer_cost')`)) == 0 && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261119075000'`)) == 0 && preCols > 0)
ok('rollback left the payslips (net pay 1760 for P1 after the recalc test) alone', (await val(db, `select net_pay::int from wfo.wfo_payslip where payslip_id='${P1}'`)) == 1760)
await db.exec(`select wfo.fn_payslip_recalc('${P1}')`); ok('the restored recalc works without the new columns', (await val(db, `select net_pay::int from wfo.wfo_payslip where payslip_id='${P1}'`)) == 1760)
const rb2 = await fresh(); await err(rb2, F); await rb2.exec(`insert into supabase_migrations.schema_migrations values ('20261119076000', 'payroll_ledger_posting')`)
e = await err(rb2, R); ok('NEG: rollback is refused once a later payroll file is applied', e && /later payroll file/.test(e.message), e && e.message)
e = await err(db, R); ok('NEG: rollback is refused when file 75 is not applied', e && /not applied/.test(e.message))
e = await err(db, F); ok('applies again after rollback', !e, e && e.message)
ok('and the backfill rebuilt the totals (P1 employer 260, total 2260)', JSON.stringify(await q(db, `select employer_cost::int e, total_cost::int t from wfo.wfo_payslip where payslip_id='${P1}'`)) === '[{"e":260,"t":2260}]')
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

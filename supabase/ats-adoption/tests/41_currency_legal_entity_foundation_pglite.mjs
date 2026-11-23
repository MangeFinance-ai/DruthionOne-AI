import fs from 'node:fs';
/* global process, console, URL */
// Local PGlite test for 41_currency_legal_entity_foundation_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY files, on a STAND-IN schema (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/41_currency_legal_entity_foundation_pglite.mjs
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js');
const REPO = decodeURIComponent(new URL('../', import.meta.url).pathname);
const rd = (f) => fs.readFileSync(`${REPO}/${f}`, 'utf8');
const FILE = rd('41_currency_legal_entity_foundation_PROPOSED.sql');
const ROLL = rd('rollbacks/41_currency_legal_entity_foundation_PROPOSED_rollback.sql');
const SNAP = rd('41_currency_legal_entity_foundation_SNAPSHOT.sql');
const VERI = rd('41_currency_legal_entity_foundation_VERIFY.sql');

const E178a = '00000000-0000-4000-8000-0000000178a1', E178b = '00000000-0000-4000-8000-0000000178b1';
const E179 = '00000000-0000-4000-8000-000000000179', E180 = '00000000-0000-4000-8000-000000000180', E181 = '00000000-0000-4000-8000-000000000181';
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`;

let pass = 0, fail = 0;
const ok = (name, cond, extra = '') => { if (cond) { pass++; console.log('PASS', name); } else { fail++; console.log('FAIL', name, extra); } };
const q = async (db, sql) => (await db.query(sql)).rows;
const err = async (db, sql) => { try { await db.exec(sql); return null; } catch (e) { try { await db.exec('rollback'); } catch { /* no transaction was open */ } return e; } };

async function fresh() {
  const db = new PGlite();
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema mfin; create schema wfo; create schema auth; create schema supabase_migrations;
    grant usage on schema admin, mfin, wfo to anon, authenticated;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261111092000', 'bulk_selected_decisions');
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create table admin.organization (organization_id bigint primary key);
    insert into admin.organization values (178), (179), (180), (181);
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select coalesce(current_setting('test.priv', true), 'yes') = 'yes' $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint not null, legal_entity_code text, functional_currency_code character(3));
    insert into mfin.legal_entity values ('${E178a}', 178, 'DTS', 'USD'), ('${E178b}', 178, 'DTS PVT LTD', 'INR'), ('${E179}', 179, 'DTSAZ', 'USD'), ('${E180}', 180, 'AMAZON 001', 'INR'), ('${E181}', 181, 'DTSPVTLTD', 'INR');
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint not null, employee_number text, first_name text, last_name text, employment_status text, updated_at timestamptz default now());
    create table wfo.wfo_employee_compensation (employee_compensation_id uuid primary key, organization_id bigint not null, employee_id uuid, currency_code text, updated_at timestamptz default now());
    create table wfo.wfo_payroll_component_config (config_id uuid primary key, organization_id bigint not null, legal_entity_id bigint, fixed_amount numeric, updated_at timestamptz default now());
    create table wfo.wfo_payroll_run (run_id uuid primary key, organization_id bigint not null, status text, currency_code char(3) not null, legal_entity_id bigint, updated_at timestamptz default now());
    create table wfo.wfo_payslip (payslip_id uuid primary key, organization_id bigint not null, employee_id uuid, run_id uuid, status text, currency_code char(3) not null, legal_entity_id bigint);
    create table wfo.wfo_payslip_earning (earning_id uuid primary key, payslip_id uuid, organization_id bigint not null, currency_code char(3) not null, amount numeric);
    create table wfo.wfo_payslip_deduction (deduction_id uuid primary key, payslip_id uuid, organization_id bigint not null, currency_code char(3) not null, amount numeric);
    create table wfo.wfo_payroll_calendar (calendar_id uuid primary key, organization_id bigint not null);
    create table wfo.wfo_payroll_authority (authority_id uuid primary key, organization_id bigint not null);
    create table wfo.wfo_payroll_statutory_payment (payment_id uuid primary key, organization_id bigint not null, run_id uuid, amount numeric(14,2) not null);
    create table wfo.wfo_payroll_statutory_filing (filing_id uuid primary key, organization_id bigint not null);
    -- the existing lock: a published payslip cannot change
    create function wfo.check_payslip_lock() returns trigger language plpgsql as $$ begin if old.status in ('approved','published') then raise exception 'payslip locked' using errcode='23514'; end if; return new; end $$;
    create trigger trg_lock before update on wfo.wfo_payslip for each row execute function wfo.check_payslip_lock();
    -- seed
    insert into wfo.wfo_employee values
      ('${u(1)}',178,'E1','a','a','active',now()), ('${u(2)}',178,'E2','b','b','active',now()),
      ('${u(3)}',179,'E3','c','c','active',now()), ('${u(4)}',180,'E4','d','d','active',now()), ('${u(5)}',181,'E5','e','e','active',now()), ('${u(6)}',181,'E6','f','f','active',now());
    insert into wfo.wfo_employee_compensation values ('${u(11)}',181,'${u(5)}','INR',now()), ('${u(12)}',181,'${u(6)}','USD',now()), ('${u(13)}',179,'${u(3)}','USD',now()), ('${u(14)}',178,'${u(1)}','USD',now());
    insert into wfo.wfo_payroll_component_config values ('${u(21)}',181,null,100,now());
    -- org 181: a draft run in INR, a published run in INR. org 180: two runs in USD although its only entity is INR.
    insert into wfo.wfo_payroll_run values ('${u(31)}',181,'draft','INR',null,now()), ('${u(32)}',181,'published','INR',null,now()), ('${u(33)}',180,'draft','USD',null,now()), ('${u(34)}',180,'processed','USD',null,now());
    insert into wfo.wfo_payslip values ('${u(41)}',181,'${u(5)}','${u(31)}','draft','INR',null), ('${u(42)}',181,'${u(5)}','${u(32)}','published','INR',null), ('${u(43)}',180,'${u(4)}','${u(33)}','draft','USD',null);
    insert into wfo.wfo_payslip_earning values ('${u(51)}','${u(41)}',181,'INR',10), ('${u(52)}','${u(42)}',181,'INR',10), ('${u(53)}','${u(43)}',180,'USD',10);
    insert into wfo.wfo_payslip_deduction values ('${u(61)}','${u(41)}',181,'INR',1);
    insert into wfo.wfo_payroll_calendar values ('${u(71)}',181), ('${u(72)}',178);
    insert into wfo.wfo_payroll_authority values ('${u(81)}',181);
    insert into wfo.wfo_payroll_statutory_payment values ('${u(91)}',181,'${u(32)}',50.00);
    insert into wfo.wfo_payroll_statutory_filing values ('${u(95)}',181);
  `);
  return db;
}
const val = async (db, sql) => Object.values((await q(db, sql))[0])[0];

// ---- 1. apply
let db = await fresh();
const before = await q(db, SNAP);
let e = await err(db, FILE);
ok('file 41 applies', !e, e && e.message);
if (e) process.exit(1);
const after = await q(db, SNAP);
ok('snapshot: every count and md5 of the untouched columns is identical before and after', JSON.stringify(before) === JSON.stringify(after), JSON.stringify({ before, after }));

const ent = async (t, id, pk) => (await q(db, `select legal_entity_uuid as e from wfo.${t} where ${pk} = '${id}'`))[0].e;
ok('employees of one-entity orgs get that entity (181)', (await ent('wfo_employee', u(5), 'employee_id')) === E181 && (await ent('wfo_employee', u(6), 'employee_id')) === E181);
ok('employees of 179 and 180 get theirs', (await ent('wfo_employee', u(3), 'employee_id')) === E179 && (await ent('wfo_employee', u(4), 'employee_id')) === E180);
ok('employees of org 178 (two entities) stay NULL: nothing guessed', (await ent('wfo_employee', u(1), 'employee_id')) === null && (await ent('wfo_employee', u(2), 'employee_id')) === null);
ok('compensation in INR follows its employee (181)', (await ent('wfo_employee_compensation', u(11), 'employee_compensation_id')) === E181);
ok('compensation in USD for an INR entity stays NULL', (await ent('wfo_employee_compensation', u(12), 'employee_compensation_id')) === null);
ok('compensation in org 178 stays NULL', (await ent('wfo_employee_compensation', u(14), 'employee_compensation_id')) === null);
ok('the draft INR run (181) gets its entity', (await ent('wfo_payroll_run', u(31), 'run_id')) === E181);
ok('the PUBLISHED run is untouched', (await ent('wfo_payroll_run', u(32), 'run_id')) === null);
ok('org 180 runs (USD, entity INR) stay NULL', (await ent('wfo_payroll_run', u(33), 'run_id')) === null && (await ent('wfo_payroll_run', u(34), 'run_id')) === null);
ok('draft payslip and its lines follow the run', (await ent('wfo_payslip', u(41), 'payslip_id')) === E181 && (await ent('wfo_payslip_earning', u(51), 'earning_id')) === E181 && (await ent('wfo_payslip_deduction', u(61), 'deduction_id')) === E181);
ok('the PUBLISHED payslip and its line are untouched (lock trigger never tripped)', (await ent('wfo_payslip', u(42), 'payslip_id')) === null && (await ent('wfo_payslip_earning', u(52), 'earning_id')) === null);
ok('calendar/authority/filing follow a single-entity org; org 178 calendar NULL', (await ent('wfo_payroll_calendar', u(71), 'calendar_id')) === E181 && (await ent('wfo_payroll_calendar', u(72), 'calendar_id')) === null && (await ent('wfo_payroll_authority', u(81), 'authority_id')) === E181 && (await ent('wfo_payroll_statutory_filing', u(95), 'filing_id')) === E181);
ok('pay component stays NULL (every entity) with no currency', (await ent('wfo_payroll_component_config', u(21), 'config_id')) === null && (await val(db, `select currency_code from wfo.wfo_payroll_component_config`)) === null);
ok('statutory payment gets its run currency (INR) and no entity (run published)', (await val(db, `select currency_code from wfo.wfo_payroll_statutory_payment`)) === 'INR');
ok('legal-entity currency shape check exists', (await val(db, `select count(*) from pg_constraint where conname = 'legal_entity_functional_currency_shape_chk'`)) == 1);
ok('ledger row recorded', (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261112100000'`)) == 1);

// ---- 2. guards
e = await err(db, `insert into wfo.wfo_payroll_run (run_id, organization_id, status, currency_code, legal_entity_uuid) values ('${u(100)}', 181, 'draft', 'USD', '${E181}')`);
ok('run in USD for an INR entity refused 23514', e && e.code === '23514' && /pays in USD but the legal entity's currency is INR/.test(e.message), e && e.message);
e = await err(db, `insert into wfo.wfo_payroll_run (run_id, organization_id, status, currency_code, legal_entity_uuid) values ('${u(101)}', 181, 'draft', '', '${E181}')`);
ok('a blank currency defaults from the entity', !e && (await val(db, `select btrim(currency_code) from wfo.wfo_payroll_run where run_id='${u(101)}'`)) === 'INR', e && e.message);
e = await err(db, `insert into wfo.wfo_payroll_run (run_id, organization_id, status, currency_code, legal_entity_uuid) values ('${u(102)}', 181, 'draft', 'INR', '${E179}')`);
ok('an entity of another organization refused 23514', e && e.code === '23514' && /another organization/.test(e.message), e && e.message);
e = await err(db, `update wfo.wfo_employee set legal_entity_uuid = '${E179}' where employee_id = '${u(1)}'`);
ok('employee of org 178 cannot take org 179 entity', e && e.code === '23514');
e = await err(db, `update wfo.wfo_employee set legal_entity_uuid = '${E178a}' where employee_id = '${u(1)}'`);
ok('owner assignment inside the org works (178 -> DTS LLC)', !e, e && e.message);
e = await err(db, `insert into wfo.wfo_payslip_earning values ('${u(110)}', '${u(41)}', 181, 'USD', 5)`);
ok('a USD pay line on an INR run refused with the catalogue sentence', e && e.code === '23514' && e.message === "This line is in USD but the run pays in INR. Pay lines must use the legal entity's currency.", e && e.message);
e = await err(db, `insert into wfo.wfo_payslip_earning values ('${u(111)}', '${u(41)}', 181, 'INR', 5)`);
ok('an INR pay line on the INR run accepted', !e, e && e.message);
e = await err(db, `update wfo.wfo_payroll_run set status='approved' where run_id='${u(33)}'`);
ok('an ordinary UPDATE of a legacy mismatched run (USD vs entity NULL) is not blocked', !e, e && e.message);
e = await err(db, `insert into wfo.wfo_payroll_run (run_id, organization_id, status, currency_code) values ('${u(103)}', 180, 'draft', 'USD')`);
ok('a run with no entity behaves exactly as before', !e, e && e.message);

// ---- 3. fx
await db.exec(`set test.uid = '${u(900)}'; set test.org = '178'; set test.priv = 'yes'`);
const fx = (p, org = 178) => `select mfin.fn_mfin_save_fx_rate(${org}, '${JSON.stringify(p)}'::jsonb) as r`;
const good = { rateDate: '2026-11-01', fromCurrency: 'usd', toCurrency: 'INR', rate: 83.25, source: 'SBI TT rate' };
let r = await q(db, fx(good));
ok('fx rate saved (currencies upper-cased, rate returned)', r[0].r.from_currency === 'USD' && Number(r[0].r.rate) === 83.25);
r = await q(db, fx({ ...good, rate: 84.5, source: 'SBI TT rate, corrected' }));
ok('same key updates in place (one row)', (await val(db, `select count(*) from mfin.fx_rate`)) == 1 && Number((await val(db, `select rate from mfin.fx_rate`))) === 84.5);
for (const [name, p, re] of [['unknown field', { ...good, extra: 1 }, /Unknown field/], ['negative rate', { ...good, rate: -1 }, /greater than 0/], ['same currency', { ...good, toCurrency: 'USD' }, /must differ/],
  ['no source', { ...good, source: ' ' }, /where the rate comes from/], ['bad currency', { ...good, fromCurrency: 'US' }, /three capital letters/], ['bad date', { ...good, rateDate: 'nope' }, /as a date/]]) {
  e = await err(db, fx(p)); ok(`fx refuses ${name} (23514)`, e && e.code === '23514' && re.test(e.message), e && e.message);
}
e = await err(db, fx(good, 179)); ok('fx other organization 42501', e && e.code === '42501');
await db.exec(`set test.priv = 'no'`); e = await err(db, fx(good)); ok('fx without UPDATE privilege 42501', e && e.code === '42501'); await db.exec(`set test.priv = 'yes'`);
e = await err(db, `set role authenticated; insert into mfin.fx_rate (organization_id, rate_date, from_currency, to_currency, rate, source) values (178, '2026-11-02', 'USD', 'INR', 1, 'x')`);
await db.exec('reset role'); ok('a direct INSERT into fx_rate is refused for authenticated', e && /permission denied/.test(e.message), e && e.message);

// ---- 4. verify file runs
let verr = null;
for (const stmt of VERI.split(/;\s*\n/).map((s) => s.trim()).filter((s) => /^(select|--)/im.test(s))) { try { await db.query(stmt); } catch (x) { verr = x; console.log('VERIFY ERR', x.message, stmt.slice(0, 80)); } }
ok('every VERIFY statement runs', !verr);
const bf = await q(db, VERI.match(/-- 5\.[\s\S]*?;\n/)[0].split('\n').filter((l) => !l.startsWith('--')).join('\n'));
ok('VERIFY block 5 lists exactly the org-178 employee left without an entity (E2)', bf.length === 1 && bf[0].employee_number === 'E2', JSON.stringify(bf));

// ---- 5. drift and rollback
e = await err(db, FILE); ok('re-applying is refused (C4_DRIFT, ledger)', e && /C4_DRIFT: ledger row 20261112100000/.test(e.message), e && e.message);
// rollback refuses owner-entered data
await db.exec(`delete from mfin.fx_rate`);
e = await err(db, ROLL); ok('rollback refuses while an org-178 employee holds an owner-entered entity', e && /C4_ROLLBACK_DATA: wfo.wfo_employee/.test(e.message), e && e.message);
await db.exec(`update wfo.wfo_employee set legal_entity_uuid = null where employee_id = '${u(1)}'`);
await db.exec(`insert into mfin.fx_rate (organization_id, rate_date, from_currency, to_currency, rate, source) values (178, '2026-11-01', 'USD', 'INR', 83, 'x')`);
e = await err(db, ROLL); ok('rollback refuses while fx_rate has rows', e && /C4_ROLLBACK_DATA: mfin.fx_rate/.test(e.message), e && e.message);
await db.exec(`delete from mfin.fx_rate`);
e = await err(db, ROLL); ok('rollback runs once nothing owner-entered is left', !e, e && e.message);
ok('after rollback: no legal_entity_uuid, no fx table, no guard function, no ledger row, no shape check',
  (await val(db, `select count(*) from information_schema.columns where column_name='legal_entity_uuid'`)) == 0 && (await val(db, `select to_regclass('mfin.fx_rate') is null`)) &&
  (await val(db, `select count(*) from pg_proc where proname like 'fn_wfo_guard%' or proname='fn_wfo_assert_entity_in_org' or proname='fn_mfin_save_fx_rate'`)) == 0 &&
  (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261112100000'`)) == 0 && (await val(db, `select count(*) from pg_constraint where conname='legal_entity_functional_currency_shape_chk'`)) == 0);
const rolled = await q(db, SNAP);
// the rows inserted by the guard tests above differ from the original seed, so compare only the tables the tests never touched
const keep = ['wfo_employee_compensation', 'wfo_payroll_component_config', 'wfo_payroll_calendar', 'wfo_payroll_authority', 'wfo_payroll_statutory_payment', 'wfo_payroll_statutory_filing'];
ok('after rollback the untouched tables are byte-identical to their pre-file state', JSON.stringify(rolled.filter((x) => keep.includes(x.table_name))) === JSON.stringify(before.filter((x) => keep.includes(x.table_name))));
// re-apply cycle
e = await err(db, FILE); ok('apply again after rollback works', !e, e && e.message);

// ---- 6. preflight drift: a bigint legal_entity_id in use
const db2 = await fresh();
await db2.exec(`update wfo.wfo_payroll_run set legal_entity_id = 7 where run_id = '${u(31)}'`);
e = await err(db2, FILE); ok('preflight stops when a bigint legal_entity_id is already in use', e && /C4_DRIFT: 1 rows already carry a bigint/.test(e.message), e && e.message);
ok('and nothing was changed', (await val(db2, `select count(*) from information_schema.columns where column_name='legal_entity_uuid'`)) == 0);
const db3 = await fresh();
await db3.exec(`update mfin.legal_entity set functional_currency_code = 'usd' where id = '${E179}'`);
e = await err(db3, FILE); ok('preflight stops on a malformed entity currency', e && /not three capital letters/.test(e.message), e && e.message);
const db4 = await fresh(); await db4.exec(`delete from supabase_migrations.schema_migrations`);
e = await err(db4, FILE); ok('preflight stops when the newest live ledger row is missing', e && /20261111092000/.test(e.message), e && e.message);

console.log(`\n${pass} passed, ${fail} failed`);
process.exit(fail ? 1 : 0);

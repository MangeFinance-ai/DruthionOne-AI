/* global process, console, URL */
// Local PGlite test for 43_pay_component_catalog_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY files, on a STAND-IN schema (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/43_pay_component_catalog_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const FILE = rd('43_pay_component_catalog_PROPOSED.sql'), ROLL = rd('rollbacks/43_pay_component_catalog_PROPOSED_rollback.sql'), SNAP = rd('43_pay_component_catalog_SNAPSHOT.sql'), VERI = rd('43_pay_component_catalog_VERIFY.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0])[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* no transaction was open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const E_IN = u(901), E_OTHER = u(902)

async function fresh({ ledger42 = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema mfin; create schema wfo; create schema auth; create schema supabase_migrations;
    grant usage on schema wfo, admin, mfin to anon, authenticated;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${ledger42 ? `insert into supabase_migrations.schema_migrations values ('20261112110000', 'employment_tax_profile');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create table admin.organization (organization_id bigint primary key);
    insert into admin.organization values (180), (181);
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language plpgsql as $$
      declare c text; begin foreach c in array $2 loop if position(c || ':' || $3 in coalesce(current_setting('test.grants', true), '')) > 0 then return true; end if; end loop; return false; end $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint not null, legal_entity_code text, functional_currency_code char(3));
    insert into mfin.legal_entity values ('${E_IN}', 181, 'DTSPVT', 'INR'), ('${E_OTHER}', 180, 'AMZ', 'INR');
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint not null, first_name text, employee_number text default 'E', legal_entity_uuid uuid references mfin.legal_entity (id));
    insert into wfo.wfo_employee (employee_id, organization_id, first_name, legal_entity_uuid) values ('${u(1)}', 181, 'Hemant', '${E_IN}'), ('${u(2)}', 181, 'Asha', null);
    create table wfo.wfo_employee_compensation (employee_compensation_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null, compensation_type text not null,
      amount numeric not null, currency_code text, effective_from date not null, effective_to date, change_reason text, status boolean not null default true, created_at timestamptz not null default now(),
      updated_at timestamptz not null default now(), created_by bigint, updated_by bigint, created_by_auth_user_id uuid, updated_by_auth_user_id uuid, legal_entity_uuid uuid);
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason, created_at) values
      (181, '${u(1)}', 'basic', 74000, 'INR', '2026-04-01', 'Annual review', '2026-04-01'), (181, '${u(1)}', 'hra', 37000, 'INR', '2026-04-01', null, '2026-04-01'), (181, '${u(2)}', 'basic', 50000, 'USD', '2026-04-01', null, '2026-04-01');
    create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint not null, legal_entity_id bigint, component_category text not null,
      component_type text not null, component_label text not null, description text, calculation_method text not null, percentage numeric, fixed_amount numeric, borne_by text, is_statutory boolean default false,
      statutory_code text, effective_from date not null, effective_to date, is_active boolean default true, display_order integer, created_by uuid, updated_by uuid, created_at timestamptz default now(),
      updated_at timestamptz default now(), legal_entity_uuid uuid, currency_code char(3),
      constraint wfo_payroll_component_config_component_category_check check (component_category in ('earning', 'deduction')),
      constraint wfo_payroll_component_config_calculation_method_check check (calculation_method in ('fixed', 'percentage_of_basic', 'percentage_of_gross', 'slab', 'manual')));
    insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, fixed_amount, effective_from, display_order) values
      (181, 'earning', 'basic', 'Basic Salary', 'percentage_of_basic', null, '2026-01-01', 1), (181, 'deduction', 'pt', 'Professional tax', 'slab', null, '2026-01-01', 2);
  `)
  return db
}
const as = (db, org, grants) => db.exec(`set test.uid = '${u(900)}'; set test.org = '${org}'; set test.grants = '${grants}'`)
const SETUP = 'MFIN_PAYROLL_SETUP:CREATE,MFIN_PAYROLL_SETUP:UPDATE,MFIN_PAYROLL_SETUP:READ'
const good = { code: 'SPL_ALLOW', label: 'Special allowance', category: 'allowance', calculationMethod: 'fixed', fixedAmount: 5000, effectiveFrom: '2026-11-01', taxable: true, recurring: true, proratable: true, prorationRule: 'calendar_days' }
const save = (p, org = 181) => `select wfo.fn_pay_component_save(${org}, '${JSON.stringify(p)}'::jsonb) as r`

let db = await fresh()
const before = await q(db, SNAP)
let e = await err(db, FILE)
ok('file 43 applies', !e, e && e.message)
if (e) process.exit(1)
ok('snapshot: every count and md5 of the untouched columns is identical before and after', JSON.stringify(before) === JSON.stringify(await q(db, SNAP)))
ok('history baseline: one row per existing compensation line, carrying its reason or the default sentence', (await val(db, `select count(*) from wfo.wfo_compensation_change where event='baseline'`)) == 3 &&
  (await val(db, `select count(*) from wfo.wfo_compensation_change where reason = 'Annual review'`)) == 1 && (await val(db, `select count(*) from wfo.wfo_compensation_change where reason = 'Existing before pay history was kept'`)) == 2)
// history trigger
await db.exec(`insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason) values (181, '${u(1)}', 'bonus', 1000, 'INR', '2026-11-01', 'Spot award')`)
ok('a new line writes an insert history row', (await val(db, `select count(*) from wfo.wfo_compensation_change where event='insert' and component='bonus' and new_amount = 1000 and reason='Spot award'`)) == 1)
await db.exec(`update wfo.wfo_employee_compensation set amount = 1500, change_reason = 'Corrected' where compensation_type = 'bonus'`)
ok('a change of amount writes an update row with the old and the new amount', (await val(db, `select count(*) from wfo.wfo_compensation_change where event='update' and old_amount = 1000 and new_amount = 1500`)) == 1)
await db.exec(`update wfo.wfo_employee_compensation set updated_at = now() where compensation_type = 'bonus'`)
ok('an update that changes nothing recordable writes no history row', (await val(db, `select count(*) from wfo.wfo_compensation_change`)) == 5)
e = await err(db, `update wfo.wfo_compensation_change set reason = 'x'`); ok('the history cannot be updated (42501)', e && e.code === '42501', e && e.message)
e = await err(db, `delete from wfo.wfo_compensation_change`); ok('the history cannot be deleted (42501)', e && e.code === '42501', e && e.message)
// currency guard
e = await err(db, `insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from) values (181, '${u(1)}', 'x', 1, 'USD', '2026-11-01')`)
ok('a USD line for a person whose entity pays in INR is refused with the catalogue sentence', e && e.code === '23514' && e.message === "Hemant's pay is set in USD, but DTSPVT pays in INR. Change the pay currency or move Hemant to the right legal entity.", e && e.message)
e = await err(db, `insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from) values (181, '${u(2)}', 'x', 1, 'USD', '2026-11-01')`)
ok('a person with no legal entity is unaffected', !e, e && e.message)
// catalog checks
const cfg = (cat, method, extra = '') => `insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, effective_from ${extra ? ', ' + extra.split('|')[0] : ''}) values (181, '${cat}', 'other', 'T', '${method}', '2026-01-01' ${extra ? ', ' + extra.split('|')[1] : ''})`
e = await err(db, cfg('allowance', 'rule')); ok('the new categories and methods are accepted', !e, e && e.message)
e = await err(db, cfg('bogus', 'fixed')); ok('an unknown category is refused', e && e.code === '23514')
e = await err(db, cfg('earning', 'percent_of_base')); ok('percent_of_base without a base code is refused', e && e.code === '23514')
e = await err(db, cfg('employer_contribution', 'percent_of_base', 'base_code|\'BASIC\'')); ok('percent_of_base with a base code is accepted', !e, e && e.message)
e = await err(db, `insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, effective_from, effective_to) values (181, 'earning', 'other', 'T', 'fixed', '2026-05-01', '2026-04-01')`)
ok('a component that ends before it starts is refused', e && e.code === '23514')
// functions
await as(db, 181, SETUP)
let r = await q(db, save(good)); ok('fn_pay_component_save creates a component (CREATE privilege)', r[0].r.code === 'SPL_ALLOW' && r[0].r.replaced_config_id === null)
r = await q(db, save({ ...good, fixedAmount: 6000, effectiveFrom: '2026-12-01' }))
ok('editing ends the active version the day before and inserts a new one', r[0].r.replaced_config_id !== null && (await val(db, `select effective_to::text from wfo.wfo_payroll_component_config where config_id = '${r[0].r.replaced_config_id}'`)) === '2026-11-30' &&
  (await val(db, `select count(*) from wfo.wfo_payroll_component_config where code='SPL_ALLOW'`)) == 2)
e = await err(db, save({ ...good, effectiveFrom: '2026-12-01', fixedAmount: 1 })); ok('a version that starts on or before the active one is refused (23505)', e && e.code === '23505', e && e.message)
e = await err(db, `insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, effective_from, code, fixed_amount) values (181, 'allowance', 'other', 'T', 'fixed', '2026-12-15', 'SPL_ALLOW', 1)`)
ok('two active versions of one code may not overlap (trigger, 23514)', e && e.code === '23514' && /already covers part of that period/.test(e.message), e && e.message)
for (const [name, p, re] of [['unknown field', { ...good, extra: 1 }, /Unknown field/], ['bad code', { ...good, code: 'x' }, /Enter a code/], ['percentage over 100', { ...good, code: 'PCT', calculationMethod: 'percentage_of_gross', percentage: 150 }, /0 to 100/],
  ['negative fixed amount', { ...good, code: 'NEG', fixedAmount: -1 }, /amount of 0 or more/], ['percent_of_base without base', { ...good, code: 'PB', calculationMethod: 'percent_of_base', percentage: 10 }, /base code/],
  ['no date', { ...good, code: 'ND', effectiveFrom: null }, /applies from/], ['entity of another organization', { ...good, code: 'EO', legalEntityId: E_OTHER }, /another organization/]]) {
  e = await err(db, save(p)); ok(`fn_pay_component_save refuses ${name} (23514)`, e && e.code === '23514' && re.test(e.message), e && e.message)
}
e = await err(db, save(good, 180)); ok('another organization is refused 42501', e && e.code === '42501')
await as(db, 181, 'WFO_HR_EMP_COMPENSATION:READ'); e = await err(db, save({ ...good, code: 'HR1' })); ok('HR (no payroll setup privilege) cannot create components (42501)', e && e.code === '42501', e && e.message)
r = await q(db, `select wfo.fn_pay_components_list(181, null, null) as r`); ok('HR can list the catalog (READ on WFO_HR_EMP_COMPENSATION)', r[0].r.components.length >= 1)
r = await q(db, `select wfo.fn_pay_components_list(181, null, 'allowance') as r`); ok('the list can be narrowed to a category', r[0].r.components.every((c) => c.category === 'allowance'))
e = await err(db, `select wfo.fn_pay_components_list(181, null, 'bogus')`); ok('an unknown category is refused', e && e.code === '23514')
await as(db, 181, ''); e = await err(db, `select wfo.fn_pay_components_list(181, null, null)`); ok('no privilege: list refused 42501', e && e.code === '42501')
await as(db, 181, SETUP)
const cid = await val(db, `select config_id from wfo.wfo_payroll_component_config where code='SPL_ALLOW' and effective_to is null`)
r = await q(db, `select wfo.fn_pay_component_set_active(181, '${cid}', false) as r`); ok('set_active deactivates a component', r[0].r.is_active === false)
e = await err(db, `select wfo.fn_pay_component_set_active(181, '${u(777)}', true)`); ok('an unknown component: P0002', e && e.code === 'P0002')
await db.exec(`set test.org = ''`)
// grants
await db.exec('set role authenticated')
let g = await err(db, `select * from wfo.wfo_compensation_change`); ok('authenticated cannot read the pay history directly', g && /permission denied/.test(g.message))
g = await err(db, `select * from wfo.c6_check_backup`); ok('authenticated cannot read the check backup', g && /permission denied/.test(g.message))
await db.exec('reset role')
let verr = null
for (const stmt of VERI.split(/;\s*\n/).map((s) => s.trim()).filter((s) => /^(select|--)/im.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('VERIFY ERR', x.message) } }
ok('every VERIFY statement runs', !verr)
// drift, rollback
e = await err(db, FILE); ok('re-applying is refused (ledger)', e && /C6_DRIFT: ledger row 20261112120000/.test(e.message), e && e.message)
e = await err(db, ROLL); ok('rollback refuses while real changes, new categories or new columns are in use', e && /C6_ROLLBACK_DATA/.test(e.message), e && e.message)
await db.exec(`alter table wfo.wfo_compensation_change disable trigger trg_wfo_compensation_change_immutable; delete from wfo.wfo_compensation_change where event <> 'baseline'; alter table wfo.wfo_compensation_change enable trigger trg_wfo_compensation_change_immutable;
  delete from wfo.wfo_payroll_component_config where component_category not in ('earning','deduction') or code is not null or calculation_method not in ('fixed','percentage_of_basic','percentage_of_gross','slab','manual')`)
e = await err(db, ROLL); ok('rollback runs once nothing entered after file 43 is left', !e, e && e.message)
ok('after rollback: catalog columns, history, functions gone; both old CHECKs restored with their names', (await val(db, `select count(*) from information_schema.columns where table_schema='wfo' and column_name in ('code','cap_amount','frequency')`)) == 0 &&
  (await val(db, `select to_regclass('wfo.wfo_compensation_change') is null`)) && (await val(db, `select count(*) from pg_proc where proname like 'fn_pay_component%'`)) == 0 &&
  (await val(db, `select count(*) from pg_constraint where conname in ('wfo_payroll_component_config_component_category_check','wfo_payroll_component_config_calculation_method_check')`)) == 2 &&
  (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261112120000'`)) == 0)
e = await err(db, cfg('allowance', 'fixed')); ok('after rollback the old category CHECK refuses allowance again', e && e.code === '23514')
e = await err(db, FILE); ok('apply again after rollback works', !e, e && e.message)
e = await err(await fresh({ ledger42: false }), FILE); ok('preflight stops when file 42 is not applied', e && /file 42/.test(e.message), e && e.message)
const d2 = await fresh(); await d2.exec(`alter table wfo.wfo_payroll_component_config add constraint extra_cat_chk check (component_category <> 'zzz')`)
e = await err(d2, FILE); ok('preflight stops when a second CHECK on component_category exists', e && /exactly one CHECK on component_category/.test(e.message), e && e.message)
const d3 = await fresh(); await d3.exec(`alter table wfo.wfo_payroll_component_config add column code text`)
e = await err(d3, FILE); ok('preflight stops when a column it adds already exists', e && /already exists/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

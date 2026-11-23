/* global process, console, URL */
// Local PGlite test for 74_payroll_run_legal_entity_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
// The three replaced functions are installed from the byte-exact live copies in live-snapshots/, so the preflight's md5 baselines are the real ones.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/74_payroll_run_legal_entity_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('74_payroll_run_legal_entity_PROPOSED.sql'), R = rd('rollbacks/74_payroll_run_legal_entity_PROPOSED_rollback.sql'), V = rd('74_payroll_run_legal_entity_VERIFY.sql'), S = rd('74_payroll_run_legal_entity_SNAPSHOT.sql')
const L = (n) => rd(`live-snapshots/LIVE-${n}-2026-11-19.sql`)
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 500)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select to_jsonb(${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), APPR = u(901), NOPE = u(902)
const LE_IN = u(50), LE_US = u(51), LE_OTH = u(52), LE_OFF = u(53), LE_NOCCY = u(54)
const E = (n) => u(100 + n)
const as = (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)
const MD = { gen: '779982c5e2744b08234e565dd194149d', app: '43c8328f46fee0beabf3411141fad098', rdy: '82e918054b7adfcacf31458b40485a6b' }

async function fresh({ f73 = true, legacyRun = false } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261118022744', 'latest_live'), ('20261112100000', 'currency_legal_entity_foundation')${f73 ? `, ('20261119073000', 'payroll_account_mapping')` : ''};
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_session_account_usable() returns boolean language sql as $$ select true $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.organization (organization_id bigint primary key, currency_code text); insert into admin.organization values (181, null), (182, 'USD');
    create table admin.role (role_id bigint primary key, role_code text, status boolean default true);
    create table admin.user_role (auth_user_id uuid, organization_id bigint, role_id bigint, status boolean default true);
    insert into admin.role values (1, 'ORG_ADMIN', true);
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${HR}','MFIN_MONTHLY_PAYROLL','CREATE'), ('${HR}','MFIN_PAYROLL_HOME','READ'), ('${APPR}','MFIN_MONTHLY_PAYROLL','APPROVE'), ('${APPR}','MFIN_PAYROLL_HOME','READ'), ('${HR}','MFIN_MONTHLY_PAYROLL','APPROVE');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, legal_entity_code text, legal_name text, functional_currency_code char(3), status text);
    insert into mfin.legal_entity values ('${LE_IN}', 181, 'DTS-IN', 'DTS India', 'INR', 'ACTIVE'), ('${LE_US}', 181, 'DTS-US', 'DTS LLC', 'USD', 'ACTIVE'), ('${LE_OTH}', 182, 'OTH', 'Other', 'USD', 'ACTIVE'),
      ('${LE_OFF}', 181, 'OLD', 'Closed', 'INR', 'INACTIVE'), ('${LE_NOCCY}', 181, 'NOCCY', 'No ccy', null, 'ACTIVE');
    create table mfin.accounting_book (id uuid primary key default gen_random_uuid(), legal_entity_id uuid, book_type text, status text);
    create table mfin.bank_account (id uuid primary key default gen_random_uuid(), legal_entity_id uuid, gl_account_id uuid);
    create table mfin.payroll_account_role (role_code text primary key, is_required boolean); insert into mfin.payroll_account_role values ('SALARY_EXPENSE', true), ('PAYROLL_PAYABLE', true), ('EMPLOYER_TAX_EXPENSE', false);
    create table mfin.payroll_account_map (legal_entity_id uuid, role_code text, status text);
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text, first_name text, last_name text, employment_status text default 'active', legal_entity_uuid uuid);
    create table wfo.wfo_employee_bank_account (employee_id uuid, status boolean default true);
    create table wfo.wfo_employee_tax_profile (employee_id uuid, status boolean default true);
    create table wfo.wfo_employee_compensation (employee_id uuid, organization_id bigint, status boolean default true, effective_from date, effective_to date, compensation_type text, amount numeric, currency_code char(3), legal_entity_uuid uuid);
    create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint, legal_entity_id bigint, legal_entity_uuid uuid, is_active boolean default true, component_category text,
      calculation_method text, fixed_amount numeric, percentage numeric, effective_from date default '2026-01-01', effective_to date, display_order int, component_label text, component_type text, description text, borne_by text, is_statutory boolean default false, statutory_code text, currency_code char(3));
    create table wfo.wfo_payroll_run (run_id uuid primary key default gen_random_uuid(), organization_id bigint, payroll_month date, period_start date, period_end date, status text, currency_code text, run_by_auth_user_id uuid, employee_count int,
      notes text, updated_at timestamptz, approved_at timestamptz, approved_by_auth_user_id uuid, legal_entity_uuid uuid, created_at timestamptz default now());
    create table wfo.wfo_payslip (payslip_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, run_id uuid, period_start date, period_end date, currency_code text, status text, gross_pay numeric, total_deductions numeric, net_pay numeric,
      generated_at timestamptz, approved_by_auth_user_id uuid, approved_at timestamptz, legal_entity_uuid uuid);
    create table wfo.wfo_payslip_earning (payslip_id uuid, organization_id bigint, config_id uuid, earning_type text, component_label text, description text, calculation_method text, base_amount numeric, percentage numeric, amount numeric, currency_code text, source text, display_order int, is_locked boolean, legal_entity_uuid uuid);
    create table wfo.wfo_payslip_deduction (payslip_id uuid, organization_id bigint, config_id uuid, deduction_type text, component_label text, description text, calculation_method text, base_amount numeric, percentage numeric, amount numeric, currency_code text, borne_by text,
      show_on_payslip boolean, is_statutory boolean, statutory_code text, source text, display_order int, is_locked boolean, legal_entity_uuid uuid);
    create function wfo.fn_payslip_recalc(p uuid) returns void language sql as $$ update wfo.wfo_payslip s set gross_pay = coalesce((select sum(amount) from wfo.wfo_payslip_earning where payslip_id = p), 0) where payslip_id = p $$;
    -- the file 41 triggers (stand-ins with the live sentences)
    create function wfo.fn_wfo_assert_entity_in_org() returns trigger language plpgsql security definer as $f$ begin if new.legal_entity_uuid is not null and not exists (select 1 from mfin.legal_entity le where le.id = new.legal_entity_uuid and le.organization_id = new.organization_id) then raise exception 'That legal entity belongs to another organization.' using errcode = '23514'; end if; return new; end $f$;
    create function wfo.fn_wfo_guard_entity_currency() returns trigger language plpgsql security definer as $f$ declare v_ccy text; begin if new.legal_entity_uuid is null then return new; end if; select le.functional_currency_code into v_ccy from mfin.legal_entity le where le.id = new.legal_entity_uuid; if v_ccy is null then return new; end if; if nullif(btrim(new.currency_code), '') is null then new.currency_code := v_ccy; elsif btrim(new.currency_code) <> v_ccy then raise exception 'currency differs from the entity' using errcode = '23514'; end if; return new; end $f$;
    create trigger trg_wfo_00_entity_in_org before insert or update of legal_entity_uuid on wfo.wfo_payroll_run for each row execute function wfo.fn_wfo_assert_entity_in_org();
    create trigger trg_wfo_10_entity_currency before insert or update on wfo.wfo_payroll_run for each row execute function wfo.fn_wfo_guard_entity_currency();
    create table admin.grant_gap_fix_log (id serial primary key, note text);
    grant usage on schema wfo, mfin, admin to authenticated, anon;
  `)
  await db.exec(L('fn_wfo_generate_payroll_run')); await db.exec(L('fn_wfo_approve_payroll_run')); await db.exec(L('fn_payroll_readiness'))
  await db.exec(`grant execute on all functions in schema wfo to authenticated`)
  // employees: E1 and E2 are in the INR entity (E1 INR pay, E2 USD pay only); E3 has no entity; E4 is in the USD entity; E5 is in the INR entity with no pay; E6 INR entity with blank-currency pay
  await db.exec(`
    insert into wfo.wfo_employee (employee_id, organization_id, employee_number, first_name, last_name, legal_entity_uuid) values
      ('${E(1)}',181,'E1','Asha','A','${LE_IN}'), ('${E(2)}',181,'E2','Ravi','B','${LE_IN}'), ('${E(3)}',181,'E3','Zed','C',null), ('${E(4)}',181,'E4','Ned','D','${LE_US}'), ('${E(5)}',181,'E5','Pat','E','${LE_IN}'), ('${E(6)}',181,'E6','Lia','F','${LE_IN}');
    insert into wfo.wfo_employee_compensation (employee_id, organization_id, effective_from, compensation_type, amount, currency_code) values
      ('${E(1)}',181,'2026-01-01','basic',100000,'INR'), ('${E(2)}',181,'2026-01-01','basic',5000,'USD'), ('${E(3)}',181,'2026-01-01','basic',90000,'INR'), ('${E(4)}',181,'2026-01-01','basic',6000,'USD'), ('${E(6)}',181,'2026-01-01','basic',80000,null);
    insert into wfo.wfo_payroll_component_config (organization_id, component_category, calculation_method, percentage, display_order, component_label, component_type, borne_by, is_statutory, statutory_code, currency_code) values
      (181,'deduction','percentage_of_basic',12,1,'Provident Fund','pf_employee','employee',true,'EPF',null),
      (181,'deduction','percentage_of_basic',5,2,'US only deduction','other','employee',false,null,'USD'),
      (181,'allowance','fixed',null,3,'Not read','other','employee',false,null,null);
  `)
  if (legacyRun) await db.exec(`insert into wfo.wfo_payroll_run (organization_id, payroll_month, period_start, period_end, status, currency_code, employee_count) values (181,'2026-10-01','2026-10-01','2026-10-31','draft','USD',0)`)
  return db
}

// ───────── preflight ─────────
let db = await fresh({ f73: false })
let e = await err(db, F); ok('preflight stops when file 73 is not applied', e && /file 73/.test(e.message), e && e.message)
db = await fresh()
await db.exec(`create or replace function wfo.fn_payroll_readiness(p_organization_id bigint, p_payroll_month date) returns jsonb language sql as $$ select '{}'::jsonb $$`)
e = await err(db, F); ok('preflight stops when a function to be replaced has changed since the baseline', e && /fn_payroll_readiness has changed/.test(e.message), e && e.message)
db = await fresh()
ok('the stand-in carries the three live baselines', (await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_wfo_generate_payroll_run'`)) === MD.gen && (await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_wfo_approve_payroll_run'`)) === MD.app && (await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_payroll_readiness'`)) === MD.rdy)
e = await err(db, F); ok('file 74 applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
ok('no overload of the old generator, 4 functions secdef with the live search_path', (await val(db, `select count(*) from pg_proc where proname = 'fn_wfo_generate_payroll_run'`)) == 1 && (await val(db, `select count(*) from pg_proc where proname in ('fn_wfo_generate_payroll_run','fn_wfo_generate_payroll_run_for_entity','fn_wfo_approve_payroll_run','fn_payroll_readiness') and prosecdef and proconfig @> array['search_path=wfo, pg_temp']`)) == 4)

// ───────── the generator for an entity ─────────
await as(db, HR)
const gen = (le, org = 181, m = '2026-11-01') => js(db, `wfo.fn_wfo_generate_payroll_run_for_entity(${org}, '${m}', ${le === null ? 'null' : `'${le}'`})`)
let r = await gen(LE_IN)
ok('generates for the INR entity: run carries the entity and the ENTITY currency (the organization has none, so no USD fallback)', !r.e && r.v.legal_entity_uuid === LE_IN && r.v.currency_code === 'INR', r.e && r.e.message)
const runId = r.v?.run_id
ok('payslips: only the INR entity\'s people with INR (or blank-currency) pay: E1 and E6; stamped with the entity and currency', (await val(db, `select string_agg(e.employee_number, ',' order by e.employee_number) from wfo.wfo_payslip s join wfo.wfo_employee e using (employee_id) where s.run_id = '${runId}'`)) === 'E1,E6'
   && (await val(db, `select count(*) from wfo.wfo_payslip where run_id = '${runId}' and legal_entity_uuid = '${LE_IN}' and currency_code = 'INR'`)) == 2)
ok('earning and deduction lines are stamped with the entity and the entity currency', (await val(db, `select count(*) from wfo.wfo_payslip_earning where legal_entity_uuid is distinct from '${LE_IN}' or currency_code <> 'INR'`)) == 0
   && (await val(db, `select count(*) from wfo.wfo_payslip_deduction where legal_entity_uuid is distinct from '${LE_IN}' or currency_code <> 'INR'`)) == 0)
ok('config rows in another currency (USD-only deduction) and ungenerated categories are not written', (await val(db, `select string_agg(component_label, ',') from wfo.wfo_payslip_deduction`)) === 'Provident Fund,Provident Fund')
ok('the run notes say who was left out and why', (await val(db, `select notes from wfo.wfo_payroll_run where run_id = '${runId}'`)) === '2 payslips generated, 1 employee skipped (no compensation); 1 employee skipped (compensation currency differs from the entity currency INR); 1 employee has no legal entity and is not in this run', await val(db, `select notes from wfo.wfo_payroll_run where run_id = '${runId}'`))
r = await gen(LE_IN); ok('NEG: the same entity and month again is refused (23505)', r.e && r.e.code === '23505' && /legal entity and month/.test(r.e.message), r.e && r.e.message)
r = await gen(LE_US); ok('a different entity in the same month is allowed, in USD', !r.e && r.v.currency_code === 'USD' && (await val(db, `select count(*) from wfo.wfo_payslip where run_id = '${r.v.run_id}'`)) == 1, r.e && r.e.message)
await db.exec(`update wfo.wfo_payroll_run set status = 'cancelled' where run_id = '${runId}'`)
r = await gen(LE_IN); ok('after cancelling, the same entity and month can be generated again', !r.e, r.e && r.e.message)
r = await gen(LE_OTH); ok('NEG: an entity of another organization is refused', r.e && r.e.code === '23514' && /another organization or is not active/.test(r.e.message))
r = await gen(LE_OFF); ok('NEG: an inactive entity is refused', r.e && r.e.code === '23514')
r = await gen(LE_NOCCY); ok('NEG: an entity with no currency is refused, naming the fix', r.e && r.e.code === '23514' && /no functional currency/.test(r.e.message), r.e && r.e.message)
r = await gen(null); ok('NEG: no entity at all is refused', r.e && r.e.code === '23514')
r = await gen(LE_IN, 182); ok('NEG: another organization (42501)', r.e && r.e.code === '42501')
await as(db, NOPE); r = await gen(LE_IN, 181, '2026-12-01'); ok('NEG: no CREATE privilege (42501)', r.e && r.e.code === '42501' && /CREATE permission/.test(r.e.message)); await as(db, HR)
r = await gen(LE_IN, 181, '2026-12-15'); ok('NEG: a month must start on the 1st (23514)', r.e && r.e.code === '23514')

// ───────── the old signature is a wrapper ─────────
r = await js(db, `wfo.fn_wfo_generate_payroll_run(181, '2027-01-01')`); ok('NEG: the old call with two active entities refuses and says what to do', r.e && r.e.code === '23514' && r.e.message === 'Choose a legal entity for this run.', r.e && r.e.message)
await db.exec(`update mfin.legal_entity set status = 'INACTIVE' where id in ('${LE_US}', '${LE_NOCCY}')`)
r = await js(db, `wfo.fn_wfo_generate_payroll_run(181, '2027-01-01')`); ok('the old call works when the organization has exactly ONE active entity, and returns that entity\'s run', !r.e && r.v.legal_entity_uuid === LE_IN && r.v.currency_code === 'INR', r.e && r.e.message)
await db.exec(`update mfin.legal_entity set status = 'ACTIVE' where id in ('${LE_US}', '${LE_NOCCY}')`)
await as(db, HR, 182); r = await js(db, `wfo.fn_wfo_generate_payroll_run(181, '2027-02-01')`); ok('NEG: the old call refuses another organization (42501)', r.e && r.e.code === '42501'); await as(db, HR)

// ───────── the entity-required trigger and the unique index ─────────
e = await err(db, `insert into wfo.wfo_payroll_run (organization_id, payroll_month, period_start, period_end, status, currency_code) values (181, '2027-03-01', '2027-03-01', '2027-03-31', 'draft', 'INR')`)
ok('NEG: a direct insert with no entity is refused', e && /needs a legal entity/.test(e.message), e && e.message)
e = await err(db, `insert into wfo.wfo_payroll_run (organization_id, payroll_month, period_start, period_end, status, currency_code) values (181, '2027-03-01', '2027-03-01', '2027-03-31', 'cancelled', 'INR')`); ok('a cancelled run with no entity may still be inserted', !e, e && e.message)
e = await err(db, `insert into wfo.wfo_payroll_run (organization_id, payroll_month, period_start, period_end, status, currency_code, legal_entity_uuid) values (181, '2026-11-01', '2026-11-01', '2026-11-30', 'draft', 'INR', '${LE_IN}')`)
ok('NEG: the unique index refuses a second non-cancelled run for the same entity and month', e && /wfo_payroll_run_entity_month_uq|duplicate/.test(e.message), e && e.message)
const leg = await fresh({ legacyRun: true }); await err(leg, F); await as(leg, HR)
let rl = await js(leg, `wfo.fn_wfo_generate_payroll_run_for_entity(181, '2026-10-01', '${LE_IN}')`)
ok('a LEGACY untagged run for the month blocks it with a clear message', rl.e && rl.e.code === '23505' && /no legal entity already exists/.test(rl.e.message), rl.e && rl.e.message)
e = await err(leg, `update wfo.wfo_payroll_run set status = 'processing' where legal_entity_uuid is null`); ok('a legacy row can still be UPDATED after the trigger exists (insert trigger, not a check)', !e, e && e.message)

// ───────── approve ─────────
await as(db, APPR)
const open = await q(db, `select run_id from wfo.wfo_payroll_run where status = 'draft' and legal_entity_uuid = '${LE_IN}' and payroll_month = '2026-11-01'`)
r = await js(db, `wfo.fn_wfo_approve_payroll_run('${open[0].run_id}')`); ok('approve: a run with an entity is approved by someone else (existing path unchanged)', !r.e && r.v.status === 'processing', r.e && r.e.message)
await as(db, HR); const mine = await gen(LE_IN, 181, '2027-04-01')
r = await js(db, `wfo.fn_wfo_approve_payroll_run('${mine.v.run_id}')`); ok('approve: the maker-checker rule is intact (the generator cannot approve)', r.e && r.e.code === '42501' && /someone else must approve/.test(r.e.message), r.e && r.e.message)
await as(leg, APPR)
r = await js(leg, `wfo.fn_wfo_approve_payroll_run((select run_id from wfo.wfo_payroll_run where legal_entity_uuid is null limit 1))`)
ok('NEG: a run with no legal entity cannot be approved (and the message names the fix)', r.e && r.e.code === '23514' && /no legal entity.*generate it again/.test(r.e.message) || (r.e && /only a draft run/.test(r.e.message)), r.e && r.e.message)
await leg.exec(`update wfo.wfo_payroll_run set status = 'draft' where legal_entity_uuid is null`); await as(leg, APPR)
r = await js(leg, `wfo.fn_wfo_approve_payroll_run((select run_id from wfo.wfo_payroll_run where legal_entity_uuid is null limit 1))`)
ok('NEG: a DRAFT run with no legal entity cannot be approved', r.e && r.e.code === '23514' && /This run has no legal entity\. Cancel it and generate it again for a legal entity\./.test(r.e.message), r.e && r.e.message)

// ───────── readiness ─────────
await db.exec(`insert into mfin.accounting_book (legal_entity_id, book_type, status) values ('${LE_IN}', 'PRIMARY', 'ACTIVE'); insert into mfin.payroll_account_map values ('${LE_IN}', 'SALARY_EXPENSE', 'ACTIVE'), ('${LE_IN}', 'PAYROLL_PAYABLE', 'ACTIVE'); insert into mfin.bank_account (legal_entity_id, gl_account_id) values ('${LE_IN}', '${u(5)}')`)
await db.exec(`insert into wfo.wfo_payroll_component_config (organization_id, component_category, calculation_method, display_order, component_label, component_type) values (181, 'reimbursement', 'fixed', 9, 'Reimb', 'other')`)
await as(db, HR); r = await js(db, `wfo.fn_payroll_readiness(181, '2026-11-01')`)
const ent = (r.v?.entities ?? []).find((x) => x.code === 'DTS-IN')
ok('readiness keeps every existing key', !r.e && ['organization_id','payroll_month','currency_code','existing_run','people'].every((k) => k in r.v), r.e && r.e.message)
ok('readiness: people carry has_entity (E3 false, others true)', r.v.people.find((p) => p.employee_number === 'E3').has_entity === false && r.v.people.find((p) => p.employee_number === 'E1').has_entity === true && 'has_pay' in r.v.people[0] && 'issues' in r.v.people[0])
ok('readiness: employees_without_entity = 1', r.v.employees_without_entity === 1)
ok('readiness: entity flags (book, account map, bank) for the mapped INR entity; the USD entity is not ready', ent && ent.has_primary_book && ent.account_map_ready && ent.has_bank_ledger_account && ent.active_employees === 4 && r.v.entities.find((x) => x.code === 'DTS-US').account_map_ready === false, JSON.stringify(r.v.entities))
ok('readiness: compensation currency mismatch counts E2 (USD pay in an INR entity) = 1', r.v.compensation_currency_mismatch === 1, r.v.compensation_currency_mismatch)
ok('readiness: config rows the generator ignores are counted (allowance + reimbursement = 2)', r.v.config_rows_not_generated === 2, r.v.config_rows_not_generated)
await as(db, NOPE); r = await js(db, `wfo.fn_payroll_readiness(181, '2026-11-01')`); ok('readiness still needs READ on payroll (42501)', r.e && r.e.code === '42501')

// ───────── privileges ─────────
await db.exec(`set role anon`); e = await err(db, `select wfo.fn_wfo_generate_payroll_run_for_entity(181, '2027-05-01', '${LE_IN}')`); ok('anon cannot call the new generator', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated`); e = await err(db, `select wfo.fn_wfo_require_run_entity()`); ok('authenticated cannot call the trigger function directly', e && /permission denied/.test(e.message)); await db.exec('reset role')

// ───────── SNAPSHOT + VERIFY run ─────────
let verr = null, ran = 0
const fresh2 = await fresh()
for (const [d, text] of [[fresh2, S], [db, V]]) {
  for (const stmt of text.split(/;\s*\n/).map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^(select|with)/i.test(s))) { try { await d.query(stmt); ran++ } catch (x) { verr = x; console.log('SQL ERR', x.message, '\n', stmt.slice(0, 160)) } }
}
ok(`every SNAPSHOT (before) and VERIFY (after) statement runs (${ran})`, !verr && ran >= 17)
ok('SNAPSHOT item 3 reads 0 before apply', (await val(fresh2, `select (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_wfo_generate_payroll_run_for_entity','fn_wfo_require_run_entity'))`)) == 0)
ok('VERIFY item 1 reads 2 / 1 / 1 / 1', JSON.stringify((await q(db, `select (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_wfo_generate_payroll_run_for_entity','fn_wfo_require_run_entity')) as f, (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and not tgisinternal and tgname = 'trg_wfo_20_run_entity_required') as t, (select count(*) from pg_indexes where schemaname = 'wfo' and indexname = 'wfo_payroll_run_entity_month_uq') as i, (select count(*) from supabase_migrations.schema_migrations where version = '20261119074000') as l`))[0]) === '{"f":2,"t":1,"i":1,"l":1}')

// ───────── rollback ─────────
const preMd5 = await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_wfo_generate_payroll_run'`)
e = await err(db, R); ok('rollback runs', !e, e && e.message)
ok('rollback restores the three functions to the exact live md5 baselines', (await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_wfo_generate_payroll_run'`)) === MD.gen && (await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_wfo_approve_payroll_run'`)) === MD.app && (await val(db, `select md5(prosrc) from pg_proc where proname = 'fn_payroll_readiness'`)) === MD.rdy && preMd5 !== MD.gen)
ok('rollback dropped the new function, trigger, index and ledger row', (await val(db, `select to_regprocedure('wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)') is null and to_regprocedure('wfo.fn_wfo_require_run_entity()') is null and not exists (select 1 from pg_indexes where indexname = 'wfo_payroll_run_entity_month_uq') and not exists (select 1 from pg_trigger where tgname = 'trg_wfo_20_run_entity_required') and not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119074000')`)) === true)
ok('rollback left the generated runs (data) alone', (await val(db, `select count(*) from wfo.wfo_payroll_run where legal_entity_uuid is not null`)) > 0)
e = await err(db, F); ok('applies again after rollback', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

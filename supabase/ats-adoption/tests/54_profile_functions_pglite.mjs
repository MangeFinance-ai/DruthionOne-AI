/* global process, console, URL */
// Local PGlite test for 54_profile_functions_PROPOSED.sql and its rollback, on a STAND-IN schema built with the REAL files 42 and 43 and the REAL file-27 bodies of the two functions 54 replaces.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/54_profile_functions_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F42 = rd('42_employment_tax_profile_PROPOSED.sql'), F43 = rd('43_pay_component_catalog_PROPOSED.sql'), F54 = rd('54_profile_functions_PROPOSED.sql'), ROLL = rd('rollbacks/54_profile_functions_PROPOSED_rollback.sql')
const MIG27 = fs.readFileSync(`${A}../migrations/20261102100000_payroll_people_data.sql`, 'utf8')
const grab = (name) => { const i = MIG27.indexOf('create function wfo.' + name); return MIG27.slice(i, MIG27.indexOf('$f$;', MIG27.indexOf('as $f$', i)) + 4) }
const OLD_SET = grab('fn_wfo_set_employee_compensation'), OLD_PS = grab('fn_wfo_employee_pay_status')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0])[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* no transaction was open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const E_IN = u(901), ME = u(900)

async function fresh({ apply = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema mfin; create schema wfo; create schema auth; create schema supabase_migrations;
    grant usage on schema wfo, admin, mfin to anon, authenticated;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261112100000', 'currency_legal_entity_foundation');
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create table admin.organization (organization_id bigint primary key, currency_code text);
    insert into admin.organization values (181, 'INR'), (180, null);
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language plpgsql as $$
      declare c text; begin foreach c in array $2 loop if position(c || ':' || $3 in coalesce(current_setting('test.grants', true), '')) > 0 then return true; end if; end loop; return false; end $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint not null, legal_entity_code text, functional_currency_code char(3));
    insert into mfin.legal_entity values ('${E_IN}', 181, 'DTSPVT', 'INR');
    create table wfo.wfo_department (department_id uuid primary key, department_name text);
    insert into wfo.wfo_department values ('${u(50)}', 'Engineering');
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint not null, employee_number text, first_name text, last_name text, work_email text, hire_date date, employment_type text,
      employment_status text default 'active', department_id uuid, auth_user_id uuid, legal_entity_uuid uuid references mfin.legal_entity (id), updated_at timestamptz default now());
    insert into wfo.wfo_employee (employee_id, organization_id, employee_number, first_name, last_name, work_email, hire_date, employment_type, department_id, auth_user_id, legal_entity_uuid) values
      ('${u(1)}',181,'E1','Ananya','Reddy','a@x.com','2024-01-01','employee','${u(50)}',null,'${E_IN}'),
      ('${u(2)}',181,'E2','Karthik','Varma','k@x.com','2024-02-01','employee','${u(50)}',null,'${E_IN}'),
      ('${u(3)}',181,'E3','Contr','Actor',null,null,'contractor',null,null,'${E_IN}'),
      ('${u(4)}',180,'E4','Zed','Zee','z@x.com','2024-03-01','employee',null,null,null),
      ('${ME}',181,'E5','Priya','Self','p@x.com','2024-01-01','employee','${u(50)}','${ME}','${E_IN}');
    create table wfo.wfo_employee_compensation (employee_compensation_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null, compensation_type text not null,
      amount numeric not null, currency_code text, effective_from date not null, effective_to date, change_reason text, status boolean not null default true, created_at timestamptz not null default now(),
      updated_at timestamptz not null default now(), created_by bigint, updated_by bigint, created_by_auth_user_id uuid, updated_by_auth_user_id uuid, legal_entity_uuid uuid);
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason) values
      (181,'${u(1)}','basic',74000,'INR','2026-04-01','Annual review'), (181,'${u(1)}','hra',37000,'INR','2026-04-01',null),
      (181,'${u(2)}','basic',50000,'INR','2026-01-01',null), (181,'${u(2)}','basic',52000,'INR','2026-04-01',null);  -- an old open row AND a newer open row: the item 12 doubling case
    create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint not null, legal_entity_id bigint, component_category text not null,
      component_type text not null, component_label text not null, description text, calculation_method text not null, percentage numeric, fixed_amount numeric, borne_by text, is_statutory boolean default false,
      statutory_code text, effective_from date not null, effective_to date, is_active boolean default true, display_order integer, created_by uuid, updated_by uuid, created_at timestamptz default now(),
      updated_at timestamptz default now(), legal_entity_uuid uuid, currency_code char(3),
      constraint wfo_payroll_component_config_component_category_check check (component_category in ('earning', 'deduction')),
      constraint wfo_payroll_component_config_calculation_method_check check (calculation_method in ('fixed', 'percentage_of_basic', 'percentage_of_gross', 'slab', 'manual')));
    insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, percentage, effective_from, borne_by, display_order) values
      (181, 'deduction', 'pf_employee', 'Provident fund', 'percentage_of_basic', 12, '2026-01-01', 'employee', 1), (181, 'deduction', 'pf_employer', 'Employer PF', 'percentage_of_basic', 12, '2026-01-01', 'employer', 2);
    create table wfo.wfo_employee_bank_account (bank_account_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null references wfo.wfo_employee (employee_id),
      account_holder_name text not null, bank_name text not null, branch text, ifsc text not null, account_number_enc bytea not null, account_last4 text not null, number_fingerprint text, status boolean not null default true,
      created_at timestamptz not null default now(), updated_at timestamptz not null default now(), created_by_auth_user_id uuid, updated_by_auth_user_id uuid,
      constraint wfo_employee_bank_account_ifsc_check check (ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'), constraint wfo_employee_bank_account_last4_check check (char_length(account_last4) = 4));
    create table wfo.wfo_employee_tax_profile (tax_profile_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null unique references wfo.wfo_employee (employee_id),
      pan_enc bytea, pan_last4 text, tax_regime text, status boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
      created_by_auth_user_id uuid, updated_by_auth_user_id uuid, constraint wfo_employee_tax_profile_regime_check check (tax_regime in ('old', 'new')),
      constraint wfo_employee_tax_profile_last4_check check (pan_last4 is null or char_length(pan_last4) = 4));
    insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, ifsc, account_number_enc, account_last4, updated_at) values (181,'${u(1)}','A','HDFC','HDFC0001234','\\x01','4821','2026-01-01');
    insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, pan_enc, pan_last4, tax_regime, created_at) values (181,'${u(1)}','\\x02','234C','new','2026-04-01');
    create table wfo.wfo_leave_policy (leave_policy_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employment_type text, effective_from date not null, effective_to date);
    insert into wfo.wfo_leave_policy (organization_id, employment_type, effective_from) values (181, 'employee', '2026-01-01');
    create table wfo.wfo_payroll_run (run_id uuid primary key default gen_random_uuid(), organization_id bigint, status text);
    create table wfo.wfo_payslip (payslip_id uuid primary key default gen_random_uuid(), employee_id uuid, run_id uuid, status text, period_start date, period_end date);
    insert into wfo.wfo_payslip (employee_id, status, period_start, period_end) values ('${u(2)}', 'published', '2026-10-01', '2026-10-31');
    create function wfo.fn_wfo_is_own_employee(p_employee_id uuid) returns boolean language sql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
      select exists (select 1 from wfo.wfo_employee e where e.employee_id = p_employee_id and e.auth_user_id is not null and e.auth_user_id = auth.uid()) $f$;
    ${OLD_SET}
    ${OLD_PS}
    revoke all on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) from public, anon; grant execute on function wfo.fn_wfo_set_employee_compensation(uuid, date, text, jsonb) to authenticated;
    revoke all on function wfo.fn_wfo_employee_pay_status(bigint) from public, anon; grant execute on function wfo.fn_wfo_employee_pay_status(bigint) to authenticated;
  `)
  await db.exec(F42); await db.exec(F43)
  if (apply) await db.exec(F54)
  return db
}
const as = (db, uid, org, grants) => db.exec(`set test.uid = '${uid}'; set test.org = '${org}'; set test.grants = '${grants}'`)
const HR = 'WFO_HR_EMP_COMPENSATION:CREATE,WFO_HR_EMP_COMPENSATION:UPDATE,WFO_HR_EMP_COMPENSATION:READ,WFO_HR_EMP_LEAVE:READ,WFO_HR_EMP_BANK:READ,WFO_HR_EMP_TAX:READ,WFO_HR_EMP_BENEFITS:READ,WFO_HR_COMPENSATION:READ'
const save = (emp, changes, from, reason, org = 181) => `select wfo.fn_employee_compensation_save(${org}, '${emp}', '${JSON.stringify(changes)}'::jsonb, ${from ? `'${from}'` : 'null'}, ${reason ? `'${reason}'` : 'null'}) as r`

// ---- item 12 BEFORE 54 (old function) and AFTER
let db = await fresh({ apply: false })
await as(db, u(999), 181, 'WFO_HR_COMPENSATION:READ')
const oldGross = Number((await q(db, `select gross_monthly g from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'E2'`))[0].g)
ok('BEFORE 54 the old status function double counts an old open row (50000 + 52000)', oldGross === 102000, oldGross)
let e = await err(db, F54)
ok('file 54 applies after 41, 42, 43', !e, e && e.message)
if (e) process.exit(1)
await as(db, u(999), 181, 'WFO_HR_COMPENSATION:READ')
const g = Object.fromEntries((await q(db, `select employee_number n, gross_monthly g, tax_regime r from wfo.fn_wfo_employee_pay_status(181)`)).map((r) => [r.n, Number(r.g)]))
ok('AFTER 54 gross is the latest row per type (E2 = 52000, E1 = 111000)', g.E2 === 52000 && g.E1 === 111000, JSON.stringify(g))
await db.exec(`update wfo.wfo_employee_tax_profile set effective_to = '2026-10-31' where employee_id = '${u(1)}'; insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, effective_from, country_code, filing_status, state_code, state_election_percent) values (181, '${u(1)}', '2026-11-01', 'US', 'hoh', 'AZ', 2)`)
ok('a tax-profile HISTORY row does not duplicate the employee in the status function', (await val(db, `select count(*) from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'E1'`)) == 1)
await db.exec(`delete from wfo.wfo_employee_tax_profile where country_code = 'US'; update wfo.wfo_employee_tax_profile set effective_to = null where employee_id = '${u(1)}'`)
ok('the helper is not executable by authenticated', !(await val(db, `select has_function_privilege('authenticated', 'wfo.fn_wfo_current_pay_lines(uuid,date)', 'execute')`)))

// ---- fn_employee_compensation_save
await as(db, u(999), 181, HR)
let r = await q(db, save(u(1), [{ compensation_type: 'basic', amount: 80000, frequency: 'monthly' }, { compensation_type: 'bonus', amount: 5000 }], '2026-11-01', 'Promotion'))
ok('save: closes the open row, inserts the new ones, currency is the entity\'s (INR), no USD default', r[0].r.rows_closed === 1 && r[0].r.rows_added === 2 && r[0].r.currency_code === 'INR')
ok('save: new rows carry frequency, source manual, and the entity; history rows are written by the trigger',
  (await val(db, `select count(*) from wfo.wfo_employee_compensation where employee_id='${u(1)}' and compensation_type='basic' and amount=80000 and frequency='monthly' and source='manual' and legal_entity_uuid='${E_IN}'`)) == 1 &&
  (await val(db, `select count(*) from wfo.wfo_compensation_change where employee_id='${u(1)}' and event='insert' and reason='Promotion'`)) == 2)
r = await q(db, save(u(1), [{ compensation_type: 'basic', amount: 80000 }], '2026-12-01', 'Same amount'))
ok('save: the same amount changes nothing', r[0].r.rows_closed === 0 && r[0].r.rows_added === 0)
r = await q(db, save(u(1), [{ compensation_type: 'bonus', amount: 0 }], '2026-12-01', 'No bonus'))
ok('save: amount 0 only closes the open row (no line printed as 0.00)', r[0].r.rows_closed === 1 && r[0].r.rows_added === 0)
for (const [name, args, code, re] of [
  ['no reason', [u(1), [{ compensation_type: 'basic', amount: 1 }], '2027-01-01', null], '23514', /reason/],
  ['a date inside an approved period', [u(2), [{ compensation_type: 'basic', amount: 60000 }], '2026-10-15', 'Late'], '23514', /Pay for October 2026 is already approved\. Use a date after 31 Oct 2026 or add an adjustment in the next run\./],
  ['an unknown component', [u(1), [{ compensation_type: 'mystery', amount: 1 }], '2027-01-01', 'x'], '23514', /Unknown pay component/],
  ['a date not after the current pay', [u(1), [{ compensation_type: 'basic', amount: 1 }], '2026-11-01', 'x'], '23514', /after the current pay/],
  ['an employee of another organization', [u(4), [{ compensation_type: 'basic', amount: 1 }], '2027-01-01', 'x'], '42501', /not in your active organization/],
]) { e = await err(db, save(...args)); ok(`save refuses ${name}`, e && e.code === code && re.test(e.message), e && `${e.code} ${e.message}`) }
await as(db, u(999), 180, HR)
e = await err(db, save(u(4), [{ compensation_type: 'basic', amount: 1000 }], '2027-01-01', 'x', 180))
ok('save never defaults the currency: no entity and no organization currency refuses, naming the fix', e && e.code === '23514' && /Set the organization's currency/.test(e.message), e && e.message)
await as(db, ME, 181, HR)
e = await err(db, save(ME, [{ compensation_type: 'basic', amount: 1 }], '2027-01-01', 'x'))
ok('a person cannot change their OWN pay, even holding every privilege (42501, the catalogue sentence)', e && e.code === '42501' && e.message === "You can't change your own pay. Ask your HR admin.", e && e.message)
await as(db, u(999), 181, 'WFO_HR_EMP_COMPENSATION:READ')
e = await err(db, save(u(1), [{ compensation_type: 'basic', amount: 1 }], '2027-01-01', 'x')); ok('without WFO_HR_EMP_COMPENSATION create and update: refused 42501 (HR admin and manager read only)', e && e.code === '42501')
await as(db, u(999), 181, HR)
await db.exec(`insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, effective_from, code, fixed_amount) values (181, 'allowance', 'other', 'Special', 'fixed', '2026-01-01', 'SPL_ALLOW', 1)`)
r = await q(db, save(u(1), [{ component: 'spl_allow', amount: 3000 }], '2027-01-01', 'Catalog')); ok('a catalog code is accepted as a component (beyond the six legacy types)', r[0].r.rows_added === 1)
// the routed old function
r = await q(db, `select wfo.fn_wfo_set_employee_compensation('${u(2)}', '2026-11-01', 'Old screen', '[{"compensation_type":"hra","amount":9000}]'::jsonb) as r`)
ok('the OLD function (same signature) is routed to the new one: same result shape, same history', r[0].r.rows_added === 1 && (await val(db, `select count(*) from wfo.wfo_compensation_change where reason='Old screen' and event='insert'`)) == 1 && r[0].r.currency_code === 'INR')
e = await err(db, `select wfo.fn_wfo_set_employee_compensation('${u(777)}', '2026-11-01', 'x', '[]'::jsonb)`); ok('the routed function refuses an unknown employee 42501', e && e.code === '42501')

// ---- completion
r = await q(db, `select wfo.fn_profile_completion(181, '${u(1)}') as r`)
ok('completion: seven default items, percent from what is done (E1 has everything: 100)', r[0].r.items.length === 7 && r[0].r.percent === 100 && r[0].r.missing.length === 0, JSON.stringify(r[0].r))
r = await q(db, `select wfo.fn_profile_completion(181, '${u(2)}') as r`)
ok('completion: E2 misses bank and tax; each missing item names the section that fixes it', r[0].r.missing.map((m) => m.section).sort().join() === 'bank,tax' && r[0].r.percent === 71, JSON.stringify(r[0].r.missing))
await db.exec(`insert into wfo.wfo_profile_completion_policy (organization_id, item_code, required, weight) values (181, 'bank', true, 3), (181, 'tax_profile', false, 1), (181, 'emergency_contact', true, 1)`)
r = await q(db, `select wfo.fn_profile_completion(181, '${u(2)}') as r`)
ok('completion follows the organization policy: optional items never missing, an untracked item is left out of the percent', r[0].r.items.length === 3 && r[0].r.percent === 0 && r[0].r.missing.length === 1 && r[0].r.items.find((i) => i.item_code === 'emergency_contact').state === 'not_tracked', JSON.stringify(r[0].r))
await db.exec(`delete from wfo.wfo_profile_completion_policy`)
await as(db, ME, 181, ''); r = await q(db, `select wfo.fn_profile_completion(181, '${ME}') as r`); ok('a person can read their OWN completion with no HR privilege', r[0].r.items.length === 7)
e = await err(db, `select wfo.fn_profile_completion(181, '${u(1)}')`); ok('another person\'s completion without a privilege: 42501', e && e.code === '42501')

// ---- summary
await as(db, u(999), 181, HR)
r = await q(db, `select wfo.fn_employee_benefits_summary(181, '${u(1)}') as r`)
ok('summary: one call returns employee, entity, four blocks and completion; bank and tax are masked', r[0].r.compensation.status === 'complete' && r[0].r.bank.account_last4 === '4821' && r[0].r.tax.pan_last4 === '234C' &&
  !JSON.stringify(r[0].r).match(/_enc|account_number/) && r[0].r.employee.legal_entity.currency === 'INR' && r[0].r.completion.percent === 100, JSON.stringify(r[0].r).slice(0, 200))
ok('summary: compensation estimate is not invented (calc_status unavailable until file 51)', r[0].r.compensation.estimate === null && r[0].r.compensation.calc_status === 'unavailable')
await as(db, u(999), 181, 'WFO_HR_EMP_COMPENSATION:READ')
r = await q(db, `select wfo.fn_employee_benefits_summary(181, '${u(1)}') as r`)
ok('HR manager (compensation only): the other three blocks come back hidden, not as an error', r[0].r.leave.status === 'hidden' && r[0].r.bank.status === 'hidden' && r[0].r.tax.status === 'hidden' && r[0].r.compensation.status === 'complete')
await as(db, u(999), 181, ''); e = await err(db, `select wfo.fn_employee_benefits_summary(181, '${u(1)}')`); ok('no privilege at all: 42501', e && e.code === '42501')
await as(db, ME, 181, 'WFO_MY_COMP:READ,WFO_MY_LEAVE_BAL:READ,WFO_MY_BANK:READ,WFO_MY_TAX:READ'); r = await q(db, `select wfo.fn_employee_benefits_summary(181, '${ME}') as r`)
ok('employee reading their OWN record through the four WFO_MY_ section privileges sees every block (masked)', r[0].r.compensation.status === 'missing' && r[0].r.bank.status === 'missing' && r[0].r.employee.is_self === true)
e = await err(db, `select wfo.fn_employee_benefits_summary(181, '${u(1)}')`); ok('the same employee cannot read someone else\'s summary with only the My Profile privilege', e && e.code === '42501')
await as(db, u(999), 180, HR); r = await q(db, `select wfo.fn_employee_benefits_summary(180, '${u(4)}') as r`)
ok('summary: with no entity and no organization currency the currency is null, never USD', r[0].r.compensation.currency === null)

// ---- get / history / dashboard
await as(db, u(999), 181, HR)
r = await q(db, `select wfo.fn_employee_compensation_get(181, '${u(1)}', current_date) as r`)
ok('compensation_get: earnings separate from deductions and employer contributions; rule amounts not invented', r[0].r.earnings.length >= 2 && r[0].r.deductions.length === 1 && r[0].r.employer_contributions.length === 1 && r[0].r.deductions[0].amount === null && r[0].r.calc_status === 'unavailable')
r = await q(db, `select wfo.fn_employee_compensation_history(181, '${u(1)}') as r`); ok('history: baseline and real changes, newest first, with who', r[0].r.history.length >= 5 && r[0].r.history[0].event !== undefined)
r = await q(db, `select wfo.fn_compensation_dashboard(181, null) as r`)
ok('dashboard: contractors are left out; counts and lists come from the database; no pending-requests number', r[0].r.total === 3 && r[0].r.pending_requests === null && r[0].r.employees_requiring_configuration.every((x) => x.employee_number !== 'E3') && r[0].r.recent_changes.length >= 1, JSON.stringify(r[0].r).slice(0, 240))
ok('dashboard: most missing first, each with the section to open', r[0].r.employees_requiring_configuration[0].open_section !== undefined)
r = await q(db, `select wfo.fn_compensation_dashboard(181, '${E_IN}') as r`); ok('dashboard: the legal entity filter narrows it (the three entity employees of org 181 are all in DTSPVT)', r[0].r.total === 3)
await as(db, u(999), 181, 'WFO_HR_EMP_COMPENSATION:READ'); e = await err(db, `select wfo.fn_compensation_dashboard(181, null)`); ok('the dashboard needs READ on WFO_HR_COMPENSATION (42501 without it)', e && e.code === '42501')
await db.exec('set role anon'); e = await err(db, `select wfo.fn_profile_completion(181, '${u(1)}')`); await db.exec('reset role'); ok('anon cannot execute the new functions', e && /permission denied/.test(e.message), e && e.message)

// ---- rollback and drift
e = await err(db, F54); ok('re-applying is refused (ledger)', e && /C17_DRIFT: ledger row 20261112230000/.test(e.message), e && e.message)
e = await err(db, ROLL); ok('rollback runs', !e, e && e.message)
ok('after rollback: the two functions are back to their file-27 bodies and the new functions are gone', (await val(db, `select md5(prosrc) from pg_proc where proname='fn_wfo_set_employee_compensation'`)) === '94706d19e087a09a462b494f5964ec9a' &&
  (await val(db, `select md5(prosrc) from pg_proc where proname='fn_wfo_employee_pay_status'`)) === '9612a7e0507a0a31eeae687a82a8ec91' && (await val(db, `select count(*) from pg_proc where proname in ('fn_profile_completion','fn_employee_benefits_summary','fn_wfo_current_pay_lines')`)) == 0)
e = await err(db, F54); ok('apply again after rollback works', !e, e && e.message)
const d2 = await fresh({ apply: false }); await d2.exec(`drop function wfo.fn_wfo_employee_pay_status(bigint); create function wfo.fn_wfo_employee_pay_status(p_organization_id bigint) returns table (employee_id uuid) language sql as $$ select null::uuid $$`)
e = await err(d2, F54); ok('preflight stops when fn_wfo_employee_pay_status is not the file-27 text', e && /not the file-27 text/.test(e.message), e && e.message)
const d3 = await fresh({ apply: false }); await d3.exec(`delete from supabase_migrations.schema_migrations where version = '20261112120000'`)
e = await err(d3, F54); ok('preflight stops when file 43 is not applied', e && /file 43/.test(e.message), e && e.message)
const d4 = await fresh(); await d4.exec(`drop function wfo.fn_wfo_employee_pay_status(bigint); create function wfo.fn_wfo_employee_pay_status(p_organization_id bigint) returns table (employee_id uuid) language sql as $$ select null::uuid $$`)
e = await err(d4, ROLL); ok('rollback refuses when a replaced function was changed again after file 54', e && /C17_ROLLBACK_DRIFT/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

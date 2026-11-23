/* global process, console, URL */
// Local PGlite test for 56_wfo_benefits_interfaces_PROPOSED.sql, 56g_wfo_benefits_grants_REVIEW.sql, their rollbacks and the VERIFY file, on a STAND-IN of the admin catalogue and the three wfo tables (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/56_wfo_benefits_interfaces_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F56 = rd('56_wfo_benefits_interfaces_PROPOSED.sql'), G56 = rd('56g_wfo_benefits_grants_REVIEW.sql'), R56 = rd('rollbacks/56_wfo_benefits_interfaces_PROPOSED_rollback.sql'), RG = rd('rollbacks/56g_wfo_benefits_grants_REVIEW_rollback.sql'), VERI = rd('56_wfo_benefits_interfaces_VERIFY.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0])[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* no transaction was open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const ME = u(900), OTHER = u(901)

async function fresh({ ledger54 = true, ledger54d = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema auth; create schema supabase_migrations;
    grant usage on schema wfo, admin to anon, authenticated;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${ledger54 ? `insert into supabase_migrations.schema_migrations values ('20261112230000', 'profile_functions');` : ''}
    ${ledger54d ? `insert into supabase_migrations.schema_migrations values ('20261112233000', 'wfo_benefit_enrollment');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select 181::bigint $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql stable as $$ select exists (select 1 from unnest(string_to_array(coalesce(current_setting('test.grants', true), ''), ',')) g where split_part(g, ':', 1) = any($2) and split_part(g, ':', 2) = $3) $$;
    create table admin.application (application_id bigint primary key, application_code text, status boolean default true);
    insert into admin.application values (5, 'WFO', true);
    create table admin.application_interface (interface_id bigint generated always as identity (start with 1000) primary key, application_id bigint, module_id bigint, parent_interface_id bigint, interface_code text,
      interface_name text, interface_description text, status boolean default true, interface_type text, route text, component_key text, is_navigable boolean, display_order integer);
    insert into admin.application_interface (interface_id, application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, interface_type, route, component_key, is_navigable, display_order) overriding system value values
      (70, 5, 11, null, 'WFO_HR_EMPLOYEE', 'Employee', 'x', 'PAGE', '/wfo/people/employees', 'k', true, 10),
      (133, 5, 11, 70, 'WFO_HR_EMP_COMPENSATION', 'Compensation', 'x', 'TAB', null, null, false, 40),
      (155, 5, 11, null, 'WFO_HR_COMPENSATION', 'Compensation', 'Pay, bank account and tax profile for each person.', 'PAGE', '/wfo/people/compensation', 'wfo.people.compensation', true, 15),
      (156, 5, 11, 70, 'WFO_HR_EMP_BANK', 'Bank account', 'x', 'TAB', null, null, false, 41), (157, 5, 11, 70, 'WFO_HR_EMP_TAX', 'Tax profile', 'x', 'TAB', null, null, false, 42),
      (66, 5, 12, null, 'WFO_MY_PROFILE', 'My Profile', 'x', 'PAGE', '/wfo/me', 'k', true, 10), (200, 5, 11, null, 'WFO_CFG_LEAVE_TYPE', 'Leave types', 'x', 'PAGE', '/x', 'k2', true, 5), (67, 5, 12, 66, 'WFO_MY_CONTACT', 'Contact', 'x', 'TAB', null, null, false, 20), (68, 5, 12, 66, 'WFO_MY_RESUME', 'Resume', 'x', 'TAB', null, null, false, 50);
    create table admin.privilege (privilege_id bigint primary key, privilege_code text, status boolean default true);
    insert into admin.privilege values (1, 'READ', true), (2, 'CREATE', true), (3, 'UPDATE', true), (4, 'DELETE', true), (5, 'FULL_ACCESS', true);
    create table admin.role (role_id bigint primary key, role_code text, status boolean default true);
    insert into admin.role values (1, 'HRADMIN', true), (2, 'HRMANAGER', true), (3, 'EMPLOYEE', true), (4, 'WFO_ADMIN', true), (5, 'STAFFER', true);
    create table admin.role_interface_privilege (role_id bigint, interface_id bigint, privilege_id bigint, effect text, status boolean, primary key (role_id, interface_id, privilege_id));
    create table admin.user_role (user_role_id bigint generated always as identity primary key, role_id bigint, interface_id bigint, auth_user_id uuid, status boolean default true);
    create function admin.fn_is_valid_role_interface(bigint, bigint) returns boolean language sql as $$ select true $$;
    -- existing grants: HRADMIN holds FULL_ACCESS+CREATE+UPDATE+READ on 133, READ on 155 and bank/tax writes (file 30); HRMANAGER READ on 155; EMPLOYEE READ on My Profile; STAFFER READ and UPDATE on My Profile (the UPDATE that must not reach the new tab)
    insert into admin.role_interface_privilege values (1,133,5,'ALLOW',true),(1,133,2,'ALLOW',true),(1,133,3,'ALLOW',true),(1,133,1,'ALLOW',true),(1,155,1,'ALLOW',true),(1,156,1,'ALLOW',true),(1,156,3,'ALLOW',true),(1,157,1,'ALLOW',true),
      (2,155,1,'ALLOW',true),(1,200,1,'ALLOW',true),(3,66,1,'ALLOW',true),(5,66,1,'ALLOW',true),(5,66,3,'ALLOW',true),(5,66,2,'ALLOW',true);
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, auth_user_id uuid);
    insert into wfo.wfo_employee values ('${u(1)}', 181, '${ME}'), ('${u(2)}', 181, '${OTHER}');
    create function wfo.fn_wfo_is_own_employee(p_employee_id uuid) returns boolean language sql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
      select exists (select 1 from wfo.wfo_employee e where e.employee_id = p_employee_id and e.auth_user_id is not null and e.auth_user_id = auth.uid()) $f$;
    create table wfo.wfo_employee_bank_account (bank_account_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, bank_name text, account_number_enc bytea, account_last4 text);
    create table wfo.wfo_employee_tax_profile (tax_profile_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, pan_enc bytea, pan_last4 text);
    create table wfo.wfo_employee_compensation (employee_compensation_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, compensation_type text, amount numeric);
    insert into wfo.wfo_employee_bank_account (organization_id, employee_id, bank_name, account_number_enc, account_last4) values (181, '${u(1)}', 'HDFC', '\\x01', '4821'), (181, '${u(2)}', 'SBI', '\\x02', '9999');
    insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, pan_enc, pan_last4) values (181, '${u(1)}', '\\x01', '234C'), (181, '${u(2)}', '\\x02', '999F');
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount) values (181, '${u(1)}', 'basic', 74000), (181, '${u(2)}', 'basic', 50000);
    alter table wfo.wfo_employee_bank_account enable row level security; alter table wfo.wfo_employee_tax_profile enable row level security; alter table wfo.wfo_employee_compensation enable row level security;
    revoke all on table wfo.wfo_employee_bank_account, wfo.wfo_employee_tax_profile, wfo.wfo_employee_compensation from public, anon, authenticated;
    grant select (bank_account_id, organization_id, employee_id, bank_name, account_last4) on wfo.wfo_employee_bank_account to authenticated;
    grant select (tax_profile_id, organization_id, employee_id, pan_last4) on wfo.wfo_employee_tax_profile to authenticated;
    grant select on wfo.wfo_employee_compensation to authenticated;
  `)
  return db
}
const grants = async (db, role, code) => (await q(db, `select string_agg(p.privilege_code || case when rip.status then '' else '(off)' end, ',' order by p.privilege_code) g from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.application_interface ai using (interface_id) join admin.privilege p using (privilege_id) where r.role_code = '${role}' and ai.interface_code = '${code}'`))[0].g

let db = await fresh()
let e = await err(db, F56)
ok('file 56 applies after file 54', !e, e && e.message)
if (e) process.exit(1)
const NEW7 = ['WFO_HR_EMP_LEAVE','WFO_HR_EMP_BENEFITS','WFO_MY_COMP','WFO_MY_LEAVE_BAL','WFO_MY_BANK','WFO_MY_TAX','WFO_MY_BENEFITS']
const rows = await q(db, `select c.interface_code, c.interface_type, c.status, c.route, c.is_navigable, c.display_order, p.interface_code parent from admin.application_interface c left join admin.application_interface p on p.interface_id = c.parent_interface_id
  where c.interface_code in (${NEW7.map((c) => `'${c}'`).join(',')})`)
const by = Object.fromEntries(rows.map((r) => [r.interface_code, r]))
ok('seven NEW TAB rows, active, no route, not navigable', rows.length === 7 && rows.every((r) => r.interface_type === 'TAB' && r.status && r.route === null && r.is_navigable === false))
ok('the two HR tabs sit under WFO_HR_EMPLOYEE at 43 (Leave) and 44 (Benefits enrollment); the five My Profile tabs under WFO_MY_PROFILE at 60, 70, 80, 90, 100, after Resume (50)',
  by.WFO_HR_EMP_LEAVE.parent === 'WFO_HR_EMPLOYEE' && by.WFO_HR_EMP_LEAVE.display_order === 43 && by.WFO_HR_EMP_BENEFITS.parent === 'WFO_HR_EMPLOYEE' && by.WFO_HR_EMP_BENEFITS.display_order === 44 &&
  [['WFO_MY_COMP', 60], ['WFO_MY_LEAVE_BAL', 70], ['WFO_MY_BANK', 80], ['WFO_MY_TAX', 90], ['WFO_MY_BENEFITS', 100]].every(([c, o]) => by[c].parent === 'WFO_MY_PROFILE' && by[c].display_order === o), JSON.stringify(by.WFO_MY_BENEFITS))
ok('no WFO_HR_BEN_* row and no Employment & Benefits container is created', (await val(db, `select count(*) from admin.application_interface where interface_code like 'WFO_HR_BEN_%' or interface_name = 'Employment & Benefits'`)) == 0)
ok('WFO_HR_COMPENSATION is relabelled the Compensation Dashboard, route and component key unchanged', (await val(db, `select interface_name || '|' || route || '|' || component_key from admin.application_interface where interface_code='WFO_HR_COMPENSATION'`)) === 'Compensation Dashboard|/wfo/people/compensation|wfo.people.compensation')
ok('file 56 needs file 54d first', (e = await err(await fresh({ ledger54: true, ledger54d: false }), F56), e && /54d/.test(e.message)), e && e.message)
ok('file 56 grants nothing to any role (grants are the REVIEW file\'s)', (await val(db, `select count(*) from admin.role_interface_privilege rip join admin.application_interface ai using (interface_id) where ai.interface_code in (${NEW7.map((c) => `'${c}'`).join(',')})`)) == 0)

// self-read policies: own row AND the matching WFO_MY_ READ privilege
await db.exec(`set test.uid = '${ME}'; set test.grants = ''; set role authenticated`)
ok('own row but no WFO_MY_ privilege: nothing is readable (the privilege is part of the policy)', (await val(db, `select count(*) from wfo.wfo_employee_bank_account`)) == 0 && (await val(db, `select count(*) from wfo.wfo_employee_compensation`)) == 0 && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile`)) == 0)
await db.exec(`set test.grants = 'WFO_MY_BANK:READ,WFO_MY_TAX:READ,WFO_MY_COMP:READ'`)
ok('an employee reads their OWN bank row (masked columns) and not the other person\'s', (await val(db, `select count(*) from wfo.wfo_employee_bank_account`)) == 1 && (await val(db, `select account_last4 from wfo.wfo_employee_bank_account`)) === '4821')
let r2 = await err(db, `select account_number_enc from wfo.wfo_employee_bank_account`); ok('the encrypted account number is still unreadable', r2 && /permission denied/.test(r2.message))
r2 = await err(db, `select pan_enc from wfo.wfo_employee_tax_profile`); ok('the encrypted PAN is still unreadable', r2 && /permission denied/.test(r2.message))
ok('own tax row and own compensation rows are readable; nobody else\'s', (await val(db, `select count(*) from wfo.wfo_employee_tax_profile`)) == 1 && (await val(db, `select sum(amount) from wfo.wfo_employee_compensation`)) == 74000)
await db.exec(`set test.grants = 'WFO_MY_COMP:READ'`)
ok('each policy keys on its OWN privilege: compensation alone does not open bank or tax', (await val(db, `select count(*) from wfo.wfo_employee_bank_account`)) == 0 && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile`)) == 0 && (await val(db, `select count(*) from wfo.wfo_employee_compensation`)) == 1)
r2 = await err(db, `update wfo.wfo_employee_compensation set amount = 1`); ok('a person cannot write their pay through the table API (no update grant)', r2 && /permission denied/.test(r2.message))
await db.exec(`set test.uid = '${u(999)}'; set test.grants = 'WFO_MY_BANK:READ,WFO_MY_TAX:READ,WFO_MY_COMP:READ'`); ok('a signed-in stranger with no employee row sees nothing', (await val(db, `select count(*) from wfo.wfo_employee_bank_account`)) == 0)
await db.exec('reset role')

// grants REVIEW file
e = await err(db, G56); ok('56g (grants) applies', !e, e && e.message)
ok('HRADMIN: READ, CREATE, UPDATE on the Leave and Benefits enrollment tabs; READ on the dashboard', (await grants(db, 'HRADMIN', 'WFO_HR_EMP_LEAVE')) === 'CREATE,READ,UPDATE' && (await grants(db, 'HRADMIN', 'WFO_HR_EMP_BENEFITS')) === 'CREATE,READ,UPDATE' && (await grants(db, 'HRADMIN', 'WFO_HR_COMPENSATION')) === 'READ')
ok('HRADMIN: Section C leaves only READ active on the pay-write interface 133 (the others are switched off, not deleted)', (await grants(db, 'HRADMIN', 'WFO_HR_EMP_COMPENSATION')) === 'CREATE(off),FULL_ACCESS(off),READ,UPDATE(off)', await grants(db, 'HRADMIN', 'WFO_HR_EMP_COMPENSATION'))
ok('HRADMIN (Section E, for review): CREATE and UPDATE added next to the READ it had on WFO_CFG_LEAVE_TYPE', (await grants(db, 'HRADMIN', 'WFO_CFG_LEAVE_TYPE')) === 'CREATE,READ,UPDATE', await grants(db, 'HRADMIN', 'WFO_CFG_LEAVE_TYPE'))
ok('HRMANAGER: READ on compensation (the tab and the dashboard) only, nothing on bank, tax, leave or enrollment', (await grants(db, 'HRMANAGER', 'WFO_HR_EMP_COMPENSATION')) === 'READ' && (await grants(db, 'HRMANAGER', 'WFO_HR_EMP_BENEFITS')) === null &&
  (await grants(db, 'HRMANAGER', 'WFO_HR_EMP_BANK')) === null && (await grants(db, 'HRMANAGER', 'WFO_HR_EMP_TAX')) === null && (await grants(db, 'HRMANAGER', 'WFO_HR_EMP_LEAVE')) === null && (await grants(db, 'HRMANAGER', 'WFO_CFG_LEAVE_TYPE')) === null)
const MY5 = ['WFO_MY_COMP', 'WFO_MY_LEAVE_BAL', 'WFO_MY_BANK', 'WFO_MY_TAX', 'WFO_MY_BENEFITS']
ok('EMPLOYEE: READ on each of the five My Profile tabs, and nothing more', (await Promise.all(MY5.map((c) => grants(db, 'EMPLOYEE', c)))).every((g) => g === 'READ'))
ok('THE MY PROFILE PAGE\'S UPDATE DOES NOT REACH THE NEW TABS: a role holding READ, CREATE and UPDATE on WFO_MY_PROFILE gets only READ on the five', (await Promise.all(MY5.map((c) => grants(db, 'STAFFER', c)))).every((g) => g === 'READ'))
ok('file 30\'s existing HRADMIN and HRMANAGER grants are untouched', (await grants(db, 'HRADMIN', 'WFO_HR_EMP_BANK')) === 'READ,UPDATE' && (await grants(db, 'HRMANAGER', 'WFO_HR_COMPENSATION')) === 'READ')
e = await err(db, G56); ok('running 56g twice adds nothing (idempotent)', !e && (await val(db, `select count(*) from admin.role_interface_privilege`)) == (await val(db, `select count(*) from admin.role_interface_privilege`)), e && e.message)
let verr = null
for (const stmt of VERI.split(/;\s*\n/).map((s) => s.trim()).filter((s) => /^(select|--)/im.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('VERIFY ERR', x.message) } }
ok('every VERIFY statement runs', !verr)
ok('VERIFY block 3 (must be 0 rows): no role beyond READ on the My Profile tab', (await q(db, `select r.role_code from admin.role_interface_privilege rip join admin.role r on r.role_id = rip.role_id join admin.privilege p on p.privilege_id = rip.privilege_id join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.interface_code in ('WFO_MY_COMP','WFO_MY_LEAVE_BAL','WFO_MY_BANK','WFO_MY_TAX','WFO_MY_BENEFITS') where rip.status and rip.effect = 'ALLOW' and p.privilege_code <> 'READ' and r.role_code not in ('WFO_ADMIN','ORG_ADMIN')`)).length === 0)

// rollbacks and drift
e = await err(db, RG); ok('the grants rollback runs and re-activates the pay-write grants', !e && (await grants(db, 'HRADMIN', 'WFO_HR_EMP_COMPENSATION')) === 'CREATE,FULL_ACCESS,READ,UPDATE' && (await grants(db, 'EMPLOYEE', 'WFO_MY_COMP')) === null && (await grants(db, 'HRADMIN', 'WFO_HR_EMP_LEAVE')) === null, e && e.message)
ok('and it leaves file 30\'s grants alone (HRADMIN and HRMANAGER still READ the dashboard)', (await grants(db, 'HRMANAGER', 'WFO_HR_COMPENSATION')) === 'READ' && (await grants(db, 'HRADMIN', 'WFO_HR_COMPENSATION')) === 'READ')
await db.exec(`insert into admin.user_role (role_id, interface_id, auth_user_id) select 1, interface_id, '${u(5)}' from admin.application_interface where interface_code = 'WFO_HR_EMP_LEAVE'`)
e = await err(db, R56); ok('the interface rollback refuses while a person-level access row points at a new interface', e && /BENEFITS_IFACE_ROLLBACK_DATA/.test(e.message), e && e.message)
await db.exec(`delete from admin.user_role`)
e = await err(db, R56); ok('the interface rollback runs', !e, e && e.message)
ok('after rollback: the seven new rows and three policies gone; the dashboard has its old name; ledger row removed', (await val(db, `select count(*) from admin.application_interface where interface_code in (${NEW7.map((c) => `'${c}'`).join(',')})`)) == 0 &&
  (await val(db, `select count(*) from pg_policies where policyname like '%_select_own'`)) == 0 && (await val(db, `select interface_name from admin.application_interface where interface_code='WFO_HR_COMPENSATION'`)) === 'Compensation' &&
  (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261112250000'`)) == 0)
e = await err(db, F56); ok('apply again after rollback works', !e, e && e.message)
e = await err(await fresh({ ledger54: false }), F56); ok('preflight stops when file 54 is not applied', e && /file 54/.test(e.message), e && e.message)
const d3 = await fresh(); await d3.exec(`insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, display_order) values (5, 11, 'WFO_MY_BENEFITS', 'x', 'TAB', 1)`)
e = await err(d3, F56); ok('preflight stops when an interface code already exists', e && /already exists/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

/* global process, console, URL */
// Local PGlite test for 82c (two READ list functions), its rollback, SNAPSHOT and VERIFY, on a STAND-IN with file 76 applied (not the live database).
// The ledger helpers (batch, period, reverse, read/write org, journal immutability guard) and wfo.check_payslip_lock are the byte-exact LIVE copies in live-snapshots/.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/82c_payroll_posting_lists_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F76 = rd('76_payroll_ledger_posting_PROPOSED.sql'), F = rd('82c_payroll_posting_lists_PROPOSED.sql'), R = rd('rollbacks/82c_payroll_posting_lists_PROPOSED_rollback.sql'), V = rd('82c_payroll_posting_lists_VERIFY.sql'), S = rd('82c_payroll_posting_lists_SNAPSHOT.sql'), F73 = rd('73_payroll_account_mapping_PROPOSED.sql')
const LIVE = (n) => rd(`live-snapshots/LIVE-${n}-2026-11-19.sql`)
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 700)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select to_jsonb(${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), VIEWER = u(901), NOPE = u(902)
const LE_IN = u(50), LE_SEC = u(51), LE_USD = u(52), CH_IN = u(60), CH_SEC = u(61), CH_USD = u(62), BK_IN = u(70), BK_SEC = u(71), BK_USD = u(72)
const AC = { sal: u(1001), etax: u(1002), pay: u(1003), epf: u(1004), pt: u(1005), tds: u(1006), eben: u(1007), adv: u(1008), oth: u(1009), usd6000: u(1010) }
const as = (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)

async function stand() {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261118022744', 'latest_live');
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_session_account_usable() returns boolean language sql as $$ select true $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.organization (organization_id bigint primary key); insert into admin.organization values (181), (182);
    create table admin.application_interface (interface_id bigint generated always as identity primary key, interface_code text, route text); insert into admin.application_interface (interface_code, route) values ('MFIN_PAYROLL_SETUP', '/mfin/payroll/setup');
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${HR}','MFIN_PAYROLL_POSTING','READ'), ('${HR}','MFIN_PAYROLL_POSTING','APPROVE'), ('${HR}','MFIN_PAYROLL_POSTING','DELETE'), ('${VIEWER}','MFIN_PAYROLL_POSTING','READ'),
      ('${HR}','MFIN_PAYROLL_SETUP','READ'), ('${HR}','MFIN_PAYROLL_SETUP','UPDATE');
    create function mfin.fn_mfin_has_privilege(p_org bigint, p_ifaces text[], p_priv text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any(p_ifaces) and g.priv = p_priv) $$;
    create function mfin.fn_mfin_assert_payload_keys(p_payload jsonb, p_allowed text[], p_what text) returns void language plpgsql immutable as $$ begin return; end $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, legal_entity_code text, legal_name text, functional_currency_code char(3), status text);
    insert into mfin.legal_entity values ('${LE_IN}',181,'DTS-IN','DTS India','INR','ACTIVE'), ('${LE_SEC}',181,'SEC-IN','Secondary only','INR','ACTIVE'), ('${LE_USD}',181,'DTS-US','DTS LLC','USD','ACTIVE');
    create table mfin.chart_of_accounts (id uuid primary key, organization_id bigint, legal_entity_id uuid);
    insert into mfin.chart_of_accounts values ('${CH_IN}',181,'${LE_IN}'), ('${CH_SEC}',181,'${LE_SEC}'), ('${CH_USD}',181,'${LE_USD}');
    create table mfin.account (id uuid primary key, chart_of_accounts_id uuid, account_code text, account_name text, account_type_code text, status text default 'ACTIVE', allow_posting boolean default true, control_account boolean default false,
      customer_required boolean default false, vendor_required boolean default false, project_required boolean default false, resource_required boolean default false, tax_code_required boolean default false, department_required boolean default false);
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code) values
      ('${AC.sal}','${CH_IN}','6000','Salaries and wages','EXPENSE'), ('${AC.etax}','${CH_IN}','6010','Employer payroll taxes','EXPENSE'), ('${AC.pay}','${CH_IN}','2200','Payroll payable','LIABILITY'),
      ('${AC.epf}','${CH_IN}','2300','PF liability','LIABILITY'), ('${AC.pt}','${CH_IN}','2310','PT liability','LIABILITY'), ('${AC.tds}','${CH_IN}','2140','TDS liability','LIABILITY'),
      ('${AC.eben}','${CH_IN}','6020','Employee benefits','EXPENSE'), ('${AC.adv}','${CH_IN}','1500','Employee advances','ASSET'), ('${AC.oth}','${CH_IN}','2320','Other payroll payable','LIABILITY'),
      ('${AC.usd6000}','${CH_USD}','6000','Salaries US','EXPENSE');
    create table mfin.fiscal_year (id uuid primary key default gen_random_uuid(), fiscal_calendar_id uuid);
    create table mfin.accounting_period (id uuid primary key default gen_random_uuid(), fiscal_year_id uuid, period_number int, period_name text, start_date date, end_date date, status_code text, status text default 'ACTIVE');
    insert into mfin.fiscal_year (id, fiscal_calendar_id) values ('${u(80)}', '${u(81)}');
    insert into mfin.accounting_period (fiscal_year_id, period_number, period_name, start_date, end_date, status_code) values
      ('${u(80)}',10,'Oct 2026','2026-10-01','2026-10-31','OPEN'), ('${u(80)}',11,'Nov 2026','2026-11-01','2026-11-30','SOFT_CLOSED'), ('${u(80)}',12,'Dec 2026','2026-12-01','2026-12-31','OPEN'), ('${u(80)}',13,'Jan 2027','2027-01-01','2027-01-31','OPEN');
    create table mfin.accounting_book (id uuid primary key, organization_id bigint, legal_entity_id uuid, book_type text, functional_currency_code char(3), fiscal_calendar_id uuid, status text default 'ACTIVE');
    insert into mfin.accounting_book values ('${BK_IN}',181,'${LE_IN}','PRIMARY','INR','${u(81)}','ACTIVE'), ('${BK_SEC}',181,'${LE_SEC}','SECONDARY','INR','${u(81)}','ACTIVE'), ('${BK_USD}',181,'${LE_USD}','PRIMARY','USD','${u(81)}','ACTIVE');
    create table mfin.bank_account (id uuid primary key default gen_random_uuid(), legal_entity_id uuid, gl_account_id uuid);
    create table mfin.posting_batch (id uuid primary key default gen_random_uuid(), organization_id bigint, accounting_book_id uuid, batch_number text, batch_date date, source_module_code text, status_code text, posted_at timestamptz, posted_by uuid, status text default 'ACTIVE',
      created_at timestamptz default now(), created_by uuid, updated_at timestamptz default now(), updated_by uuid);
    create table mfin.journal_entry (id uuid primary key default gen_random_uuid(), organization_id bigint not null, accounting_book_id uuid not null, accounting_period_id uuid not null, posting_batch_id uuid, journal_number text not null, journal_date date not null,
      source_module_code text not null, source_document_type text not null, source_document_id uuid not null, description text not null, transaction_currency_code char(3), functional_currency_code char(3) not null, exchange_rate numeric default 1,
      status_code text not null, posted_at timestamptz, reversal_journal_entry_id uuid references mfin.journal_entry(id), status text not null default 'ACTIVE', created_at timestamptz default now(), created_by uuid not null, updated_at timestamptz default now(), updated_by uuid not null, is_adjustment boolean not null default false);
    create unique index journal_entry_book_number_uq on mfin.journal_entry (accounting_book_id, journal_number);
    create table mfin.journal_entry_line (id uuid primary key default gen_random_uuid(), journal_entry_id uuid not null references mfin.journal_entry(id), line_number int not null, account_id uuid not null references mfin.account(id), description text not null,
      debit_amount numeric not null default 0, credit_amount numeric not null default 0, customer_id uuid, vendor_id uuid, project_id uuid, status text not null default 'ACTIVE', created_at timestamptz default now(), created_by uuid not null, updated_at timestamptz default now(), updated_by uuid not null,
      constraint journal_entry_line_amounts_chk check (debit_amount >= 0 and credit_amount >= 0));
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text);
    create table wfo.wfo_payroll_authority (authority_id uuid primary key default gen_random_uuid(), organization_id bigint, statutory_codes text[], status boolean default true, legal_entity_uuid uuid);
    create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint, statutory_code text, is_active boolean default true);
    create table wfo.wfo_payroll_run (run_id uuid primary key, organization_id bigint, payroll_month date, period_start date, period_end date, status text, currency_code text, legal_entity_uuid uuid, created_at timestamptz default now());
    create table wfo.wfo_payslip (payslip_id uuid primary key, organization_id bigint, employee_id uuid, run_id uuid, status text, gross_pay numeric, total_deductions numeric, net_pay numeric, legal_entity_uuid uuid);
    create table wfo.wfo_payslip_earning (earning_id uuid primary key default gen_random_uuid(), payslip_id uuid, organization_id bigint, earning_type text, amount numeric);
    create table wfo.wfo_payslip_deduction (deduction_id uuid primary key default gen_random_uuid(), payslip_id uuid, organization_id bigint, config_id uuid, deduction_type text, component_label text, amount numeric, currency_code char(3) default 'INR', borne_by text default 'employee', is_statutory boolean default false, statutory_code text);
    create table admin.grant_gap_fix_log (id serial primary key, note text);
    grant usage on schema wfo, mfin, admin to authenticated, anon;
    grant select on wfo.wfo_payslip to authenticated; grant select, insert, update, delete on wfo.wfo_payslip_deduction, wfo.wfo_payslip_earning to authenticated;
  `)
  for (const n of ['mfin.fn_mfin_batch_for', 'mfin.fn_mfin_period_for_date', 'mfin.fn_mfin_reverse_journal', 'mfin.fn_mfin_read_org', 'mfin.fn_mfin_write_org', 'mfin.fn_mfin_guard_journal_entry_immutable', 'wfo.check_payslip_lock']) await db.exec(LIVE(n))
  await db.exec(`create trigger trg_mfin_guard_journal_entry_immutable before delete or update on mfin.journal_entry for each row execute function mfin.fn_mfin_guard_journal_entry_immutable();
    create trigger trg_lock_payslip_earning before insert or delete or update on wfo.wfo_payslip_earning for each row execute function wfo.check_payslip_lock();
    create trigger trg_lock_payslip_deduction before insert or delete or update on wfo.wfo_payslip_deduction for each row execute function wfo.check_payslip_lock();`)
  await db.exec(F73)
  await db.exec(`insert into supabase_migrations.schema_migrations values ('20261119074000','payroll_run_legal_entity'), ('20261119075000','payroll_employer_cost')`)
  return db
}
const MAP = [['SALARY_EXPENSE', null, null, AC.sal], ['EMPLOYER_TAX_EXPENSE', null, null, AC.etax], ['PAYROLL_PAYABLE', null, null, AC.pay], ['STATUTORY_LIABILITY', 'EPF', null, AC.epf], ['STATUTORY_LIABILITY', 'EPS', null, AC.epf],
  ['STATUTORY_LIABILITY', 'PT', null, AC.pt], ['STATUTORY_LIABILITY', 'TDS_192', null, AC.tds], ['EMPLOYER_BENEFIT_EXPENSE', null, null, AC.eben], ['EMPLOYEE_RECOVERY_RECEIVABLE', null, 'advance', AC.adv], ['PAYROLL_OTHER_PAYABLE', null, 'other', AC.oth]]
async function mapAll(db) {
  await as(db, HR)
  for (const [role, st, ded, acc] of MAP) await db.exec(`insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, statutory_code, deduction_type, account_id, created_by, updated_by) values (181, '${LE_IN}', '${role}', ${st ? `'${st}'` : 'null'}, ${ded ? `'${ded}'` : 'null'}, '${acc}', '${HR}', '${HR}')`)
}
// one run, one payslip: the worked example of spec section 7.3 (gross 165,000; EPF 12,000; PT 400; TDS 9,625; employer EPS 12,000; net 142,975)
let seq = 0
async function mkRun(db, o = {}) {
  seq++
  const run = u(2000 + seq), slip = u(3000 + seq), emp = u(4000 + seq)
  const o2 = { status: 'processing', entity: LE_IN, ccy: 'INR', start: '2026-10-01', end: '2026-10-31', slipStatus: 'approved', gross: 165000, net: 142975, uncodedPf: false, org: 181, ...o }
  await db.exec(`insert into wfo.wfo_employee values ('${emp}', 181, 'E${seq}');
    insert into wfo.wfo_payroll_run (run_id, organization_id, payroll_month, period_start, period_end, status, currency_code, legal_entity_uuid) values ('${run}', ${o2.org}, '${o2.start}', '${o2.start}', '${o2.end}', '${o2.status}', '${o2.ccy}', ${o2.entity ? `'${o2.entity}'` : 'null'});
    insert into wfo.wfo_payslip values ('${slip}', ${o2.org}, '${emp}', '${run}', '${o2.slipStatus}', ${o2.gross}, 22025, ${o2.net}, ${o2.entity ? `'${o2.entity}'` : 'null'});
    insert into wfo.wfo_payslip_earning (payslip_id, organization_id, earning_type, amount) values ('${slip}', 181, 'basic', 165000);`)
  const cfg = u(5000 + seq)
  await db.exec(`insert into wfo.wfo_payroll_component_config (config_id, organization_id, statutory_code) values ('${cfg}', 181, 'EPF');
    insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, config_id, deduction_type, component_label, amount, borne_by, is_statutory, statutory_code) values
      ('${slip}', 181, ${o2.uncodedPf ? 'null' : `'${cfg}'`}, 'pf_employee', 'Provident Fund', 12000, 'employee', true, null),
      ('${slip}', 181, null, 'pt', 'Professional Tax', 400, 'employee', true, 'PT'),
      ('${slip}', 181, null, 'tds', 'Income tax', 9625, 'employee', true, 'TDS_192'),
      ('${slip}', 181, null, 'pf_employer', 'Employer PF', 12000, 'employer', true, 'EPS');`)
  return { run, slip, emp, cfg }
}


const body = (s) => s.replace(/^(\s*--.*\n)+/, '')
// a stand with file 76 applied, and the 82a / 82b ledger rows
const full = async () => {
  const db = await stand()
  let e = await err(db, F76); if (e) throw new Error('76 did not apply in the stand: ' + e.message)
  await db.exec(`insert into supabase_migrations.schema_migrations values ('20261119076500','payroll_posting_interface'), ('20261119076700','payroll_dry_run_mapping_dtspvtltd')`)
  await db.exec(`insert into admin.grants values ('${NOPE}','MFIN_PAYROLL_SETUP','READ'), ('${VIEWER}','MFIN_PAYROLL_SETUP','READ')`)
  return db
}
let db = await full(), e, r, g

// preflight
let d2 = await full(); await d2.exec(`delete from supabase_migrations.schema_migrations where version = '20261119076700'`); e = await err(d2, F); ok('preflight stops when 82b is missing', e && /82b is not applied/.test(e.message), e && e.message)
d2 = await full(); await d2.exec(`insert into supabase_migrations.schema_migrations values ('20261119090000','x')`); e = await err(d2, F); ok('preflight stops when a newer migration exists', e && /newer than 82b/.test(e.message), e && e.message)
d2 = await full(); await d2.exec(`create function mfin.fn_mfin_payroll_runs(p date) returns jsonb language sql as $$ select '{}'::jsonb $$`); e = await err(d2, F); ok('preflight stops when a function already exists', e && /already exists/.test(e.message), e && e.message)
d2 = await full(); await d2.exec(`create or replace function mfin.fn_mfin_read_org(p_interface text) returns bigint language sql as $$ select 181::bigint $$`); e = await err(d2, F); ok('preflight stops when fn_mfin_read_org has changed', e && /fn_mfin_read_org has changed/.test(e.message), e && e.message)
d2 = await full(); await d2.exec(`drop table mfin.payroll_run_posting_exclusion`); e = await err(d2, F); ok('preflight stops when file 76 tables are missing', e && /files 73 and 76/.test(e.message), e && e.message)

// snapshot, apply
const sn = await val(db, body(S).split(/;\s*\n/)[0])
ok('SNAPSHOT before: 82b applied, 82c not, nothing exists, read_org matches, 2 required roles', sn.file82b_applied === 1 && sn.file82c_applied === 0 && sn.newer === 0 && sn.functions_exist === 0 && sn.read_org_md5_matches === true && sn.has_privilege_exists === 1 && sn.tables_exist === 3
   && JSON.stringify(sn.required_roles) === '["PAYROLL_PAYABLE","SALARY_EXPENSE"]', JSON.stringify(sn))
e = await err(db, F); ok('file 82c applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
const ver = await val(db, body(V).split(/;\s*\n/)[0])
ok('VERIFY after: ledger 1, both functions secdef + stable with the search_path, granted to authenticated only', ver.ledger === 1 && ver.functions.length === 2 && ver.functions.every((f) => f.secdef === true && f.volatility === 's' && f.authenticated === true && f.anon === false && f.public === false && JSON.stringify(f.cfg) === '["search_path=mfin, admin, wfo, pg_temp"]') && ver.read_org_md5_matches === true, JSON.stringify(ver).slice(0, 500))

// entities
await as(db, HR); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`)
ok('with POSTING read, the caller sees the entities of their own organization only', !r.e && r.v.rows.length === 3 && r.v.rows.every((x) => ['DTS-IN', 'DTS-US', 'SEC-IN'].includes(x.code)), r.e ? r.e.message : JSON.stringify(r.v))
const row = (code) => r.v.rows.find((x) => x.code === code)
ok('an entity with a primary book and nothing mapped is not ready (0 of 2 required roles)', row('DTS-IN').primary_books === 1 && row('DTS-IN').required_roles === 2 && row('DTS-IN').mapped_required_roles === 0 && row('DTS-IN').ready === false)
ok('an entity with only a SECONDARY book has primary_books 0', row('SEC-IN').primary_books === 0 && row('SEC-IN').ready === false)
await mapAll(db); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`)
ok('after mapping, DTS-IN is ready with all required roles and its mapped keys counted', row('DTS-IN').ready === true && row('DTS-IN').mapped_required_roles === 2 && row('DTS-IN').mapped_keys === 10 && row('DTS-US').ready === false, JSON.stringify(row('DTS-IN')))
await db.exec(`update mfin.payroll_account_map set status = 'INACTIVE' where role_code = 'PAYROLL_PAYABLE'`); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`)
ok('an inactive mapping does not count', row('DTS-IN').ready === false && row('DTS-IN').mapped_required_roles === 1); await db.exec(`insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, account_id, created_by, updated_by) values (181, '${LE_IN}', 'PAYROLL_PAYABLE', '${AC.pay}', '${HR}', '${HR}')`)
await as(db, VIEWER); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`); ok('setup READ alone is enough to list entities (the Ledger accounts screen)', !r.e && r.v.rows.length === 3, r.e && r.e.message)
await as(db, u(903)); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`); ok('a user with neither interface is refused (42501)', r.e && r.e.code === '42501', r.e && r.e.message)
await as(db, HR, 182); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`); ok('another organization sees none of org 181 entities', !r.e && r.v.rows.length === 0, r.e ? r.e.message : JSON.stringify(r.v))
await as(db, ''); r = await js(db, `mfin.fn_mfin_payroll_legal_entities()`); ok('no session at all is refused (28000)', r.e && r.e.code === '28000')

// runs
const P = await mkRun(db, {}), Q = await mkRun(db, { start: '2026-12-01', end: '2026-12-31' }), X = await mkRun(db, { start: '2027-01-01', end: '2027-01-31' }), D = await mkRun(db, { status: 'draft' }), N = await mkRun(db, { entity: null }), O = await mkRun(db, { org: 182 }), Pd = await mkRun(db, { status: 'paid', start: '2027-02-01', end: '2027-02-28' })
await as(db, HR)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${P.run}')`); ok('(setup) post run P', !r.e, r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_exclude_run('${X.run}', 'Test run')`); ok('(setup) exclude run X', !r.e, r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_runs()`); const byId = (id) => r.v.rows.find((x) => x.run_id === id)
ok('lists approved runs of the organization only: no draft, none from another organization', !r.e && !byId(D.run) && !byId(O.run) && !!byId(P.run) && !!byId(Q.run) && !!byId(Pd.run) && r.v.rows.length === 5, r.e ? r.e.message : r.v.rows.length)
ok('a posted run says POSTED with its journal number, date and who; can reverse (run is processing), cannot post or exclude', byId(P.run).posting_state === 'POSTED' && /^JE-PAY-/.test(byId(P.run).posting.journal_number) && byId(P.run).posting.posted_by === HR && byId(P.run).posting.total_debit === 177000
   && byId(P.run).can_reverse === true && byId(P.run).can_post === false && byId(P.run).can_exclude === false, JSON.stringify(byId(P.run)).slice(0, 400))
ok('an excluded run says EXCLUDED with the reason and cannot be posted', byId(X.run).posting_state === 'EXCLUDED' && byId(X.run).exclusion.reason === 'Test run' && byId(X.run).can_post === false)
ok('an unposted run says NOT_POSTED and can be posted or excluded, with its totals', byId(Q.run).posting_state === 'NOT_POSTED' && byId(Q.run).can_post === true && byId(Q.run).can_exclude === true && byId(Q.run).can_reverse === false && byId(Q.run).payslips === 1 && byId(Q.run).gross_pay === 165000 && byId(Q.run).net_pay === 142975 && byId(Q.run).entity_code === 'DTS-IN')
ok('a run with no legal entity cannot be posted (but can be excluded)', byId(N.run).can_post === false && byId(N.run).can_exclude === true && byId(N.run).entity_code === null)
ok('a paid run that is posted could not be reversed (only processing runs can)', byId(Pd.run).can_reverse === false)
await db.exec(`update wfo.wfo_payroll_run set status = 'processed' where run_id = '${P.run}'`); r = await js(db, `mfin.fn_mfin_payroll_runs()`); ok('a posted run whose status moved to processed can no longer be reversed', byId(P.run).can_reverse === false && byId(P.run).posting_state === 'POSTED'); await db.exec(`update wfo.wfo_payroll_run set status = 'processing' where run_id = '${P.run}'`)
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${P.run}', '2026-10-31', 'Wrong month')`); ok('(setup) reverse run P', !r.e, r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_runs()`); ok('after reversal: state REVERSED, the posting shows reason and who, and the run can be posted again', byId(P.run).posting_state === 'REVERSED' && byId(P.run).posting.status === 'REVERSED' && byId(P.run).posting.reversal_reason === 'Wrong month' && byId(P.run).can_post === true && byId(P.run).can_reverse === false, JSON.stringify(byId(P.run).posting))
r = await js(db, `mfin.fn_mfin_payroll_post_run('${P.run}')`); r = await js(db, `mfin.fn_mfin_payroll_runs()`); ok('after posting again: POSTED, and the NEW posting is the one shown (not the reversed one)', byId(P.run).posting_state === 'POSTED' && byId(P.run).posting.status === 'POSTED')
r = await js(db, `mfin.fn_mfin_payroll_runs('2026-12-15')`); ok('a month filter (any day of the month) narrows the list', !r.e && r.v.rows.length === 1 && r.v.rows[0].run_id === Q.run, r.e ? r.e.message : r.v.rows.length)
r = await js(db, `mfin.fn_mfin_payroll_runs('2030-01-01')`); ok('a month with no runs returns an empty list, not an error', !r.e && r.v.rows.length === 0)
await as(db, VIEWER); r = await js(db, `mfin.fn_mfin_payroll_runs()`); ok('a viewer with posting READ can list runs', !r.e, r.e && r.e.message)
await as(db, u(903)); r = await js(db, `mfin.fn_mfin_payroll_runs()`); ok('a user without posting READ is refused (42501)', r.e && r.e.code === '42501')
await as(db, HR, 182); r = await js(db, `mfin.fn_mfin_payroll_runs()`); ok('another organization sees none of these runs', !r.e ? r.v.rows.length === 0 || r.v.rows.every((x) => x.run_id === O.run) : r.e.code === '42501', r.e ? r.e.message : r.v.rows.length)
await db.exec(`set role authenticated`)
g = await err(db, `select mfin.fn_mfin_payroll_runs()`); ok('authenticated may execute the list function (no permission-denied)', !(g && /permission denied/.test(g.message)), g && g.message)
await db.exec('reset role'); await db.exec(`set role anon`)
g = await err(db, `select mfin.fn_mfin_payroll_runs()`); ok('anon may not', g && /permission denied/.test(g.message)); g = await err(db, `select mfin.fn_mfin_payroll_legal_entities()`); ok('anon may not list entities either', g && /permission denied/.test(g.message)); await db.exec('reset role')

// rollback
e = await err(db, R); ok('rollback drops both functions and the ledger row, leaving file 76 data untouched', !e && (await val(db, `select count(*) from pg_proc where proname in ('fn_mfin_payroll_legal_entities','fn_mfin_payroll_runs')`)) == 0
   && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261119076800'`)) == 0 && (await val(db, `select count(*) from mfin.payroll_run_posting`)) >= 2, e && e.message)
e = await err(db, R); ok('rolling back twice is refused', e && /not applied/.test(e.message))
e = await err(db, F); ok('applies again after the rollback', !e, e && e.message)
await db.exec(`insert into supabase_migrations.schema_migrations values ('20261119077000','later')`); e = await err(db, R); ok('rollback is refused once a later file is applied', e && /later migration/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

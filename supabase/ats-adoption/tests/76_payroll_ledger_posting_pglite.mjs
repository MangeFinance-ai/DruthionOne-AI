/* global process, console, URL */
// Local PGlite test for 76_payroll_ledger_posting_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
// The ledger helpers (batch, period, reverse, read/write org, journal immutability guard) and wfo.check_payslip_lock are the byte-exact LIVE copies in live-snapshots/.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/76_payroll_ledger_posting_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('76_payroll_ledger_posting_PROPOSED.sql'), R = rd('rollbacks/76_payroll_ledger_posting_PROPOSED_rollback.sql'), V = rd('76_payroll_ledger_posting_VERIFY.sql'), S = rd('76_payroll_ledger_posting_SNAPSHOT.sql'), F73 = rd('73_payroll_account_mapping_PROPOSED.sql')
const LIVE = (n) => rd(`live-snapshots/LIVE-${n}-2026-11-19.sql`)
const LOCK_MD5 = '002bb24c25970765a1390661a649316d'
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
const n2 = (x) => Number(x)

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

// ───────── preflight ─────────
let db = await stand(); await db.exec(`delete from supabase_migrations.schema_migrations where version = '20261119075000'`)
let e = await err(db, F); ok('preflight stops when file 75 is not applied', e && /file 75/.test(e.message), e && e.message)
db = await stand(); await db.exec(`create or replace function mfin.fn_mfin_batch_for(p_org bigint, p_book uuid, p_date date, p_module text, p_actor uuid) returns uuid language sql as $$ select gen_random_uuid() $$`)
e = await err(db, F); ok('preflight stops when a ledger helper has drifted (named)', e && /mfin\.fn_mfin_batch_for has changed/.test(e.message), e && e.message)
db = await stand(); await db.exec(`alter function wfo.check_payslip_lock() security definer`); e = await err(db, F); ok('preflight stops when the lock function became SECURITY DEFINER', e && /check_payslip_lock is now SECURITY DEFINER/.test(e.message), e && e.message)
db = await stand(); await db.exec(`create or replace function wfo.check_payslip_lock() returns trigger language plpgsql as $$ begin return new; end $$`); e = await err(db, F); ok('preflight stops when the lock function has changed (md5)', e && /check_payslip_lock has changed/.test(e.message), e && e.message)
db = await stand(); await db.exec(`insert into mfin.journal_entry (organization_id, accounting_book_id, accounting_period_id, journal_number, journal_date, source_module_code, source_document_type, source_document_id, description, functional_currency_code, status_code, created_by, updated_by)
  values (181, '${BK_IN}', '${u(80)}', 'X', '2026-10-31', 'PAYROLL', 'PAYROLL_RUN', '${u(1)}', 'x', 'INR', 'POSTED', '${HR}', '${HR}')`)
e = await err(db, F); ok('preflight stops when a PAYROLL_RUN journal already exists', e && /PAYROLL_RUN already exist/.test(e.message), e && e.message)

// ───────── snapshot, apply ─────────
db = await stand()
const snap = await val(db, S.replace(/^(\s*--.*\n)+/, '').replace(/;\s*$/, ''))
ok('SNAPSHOT before: 73/74/75 applied, 76 not, nothing exists, every helper matches, no payroll journals', snap.file73_applied === 1 && snap.file74_applied === 1 && snap.file75_applied === 1 && snap.file76_applied === 0 && snap.nothing_exists.tables === 0 && snap.nothing_exists.functions === 0
  && snap.helpers.length === 7 && snap.helpers.every((h) => h.overloads === 1 && h.md5_matches === true) && snap.payroll_journals === 0 && snap.interface_posting === 0, JSON.stringify(snap).slice(0, 500))
e = await err(db, F); ok('file 76 applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
ok('lock function replaced and still SECURITY INVOKER with no SET; md5 changed', (await val(db, `select md5(prosrc) <> '${LOCK_MD5}' and not prosecdef and proconfig is null from pg_proc where proname = 'check_payslip_lock'`)) === true)
await db.exec(`set role authenticated`)
let g = await err(db, `select * from mfin.payroll_run_posting`); ok('NEG-26: authenticated cannot read the posting table through the API', g && /permission denied/.test(g.message))
g = await err(db, `select * from mfin.payroll_posting_line`); ok('NEG-26: ... nor the detail table', g && /permission denied/.test(g.message))
g = await err(db, `select * from mfin.payroll_run_posting_exclusion`); ok('NEG-26: ... nor the exclusion table', g && /permission denied/.test(g.message))
g = await err(db, `select * from mfin.v_payroll_effective_deduction`); ok('the view has no grant either', g && /permission denied/.test(g.message))
g = await err(db, `select mfin.fn_mfin_payroll_build_lines('${u(1)}')`); ok('an internal function is not callable by authenticated', g && /permission denied/.test(g.message))
g = await err(db, `select mfin.fn_mfin_payroll_post_check('${u(1)}', null, null)`); ok('... nor the header check', g && /permission denied/.test(g.message))
await db.exec('reset role'); await db.exec(`set role anon`)
g = await err(db, `select mfin.fn_mfin_payroll_post_run('${u(1)}')`); ok('NEG-25: anon cannot call post', g && /permission denied/.test(g.message))
g = await err(db, `select mfin.fn_mfin_payroll_run_is_posted('${u(1)}')`); ok('NEG-25: anon cannot call the trigger helper', g && /permission denied/.test(g.message))
await db.exec('reset role')
await mapAll(db)

// ───────── preview of the worked example ─────────
const A1 = await mkRun(db)
await as(db, HR)
let r = await js(db, `mfin.fn_mfin_payroll_post_preview('${A1.run}', null, true)`)
const lines = r.v?.journal?.lines ?? []
const by = (code, k = null) => lines.find((l) => l.account_code === code && (k === null || l.statutory_code === k))
ok('preview READY: worked example posts debit = credit = 177,000.00 over 7 lines', !r.e && r.v.status === 'READY' && n2(r.v.journal.total_debit) === 177000 && n2(r.v.journal.total_credit) === 177000 && lines.length === 7 && r.v.errors.length === 0, r.e ? r.e.message : JSON.stringify(r.v).slice(0, 600))
ok('preview: salary 165,000 Dr; employer tax 12,000 Dr; payable 142,975 Cr; PF 12,000 + 12,000; PT 400; TDS 9,625 (credits)', n2(by('6000').debit) === 165000 && n2(by('6010').debit) === 12000 && n2(by('2200').credit) === 142975 && n2(by('2300', 'EPF').credit) === 12000 && n2(by('2300', 'EPS').credit) === 12000 && n2(by('2310').credit) === 400 && n2(by('2140').credit) === 9625)
ok('preview: debit lines come first, then credit lines', lines.slice(0, 2).every((l) => n2(l.debit) > 0) && lines.slice(2).every((l) => n2(l.credit) > 0))
ok('preview: posting date defaults to the period end (31 Oct), the period is Oct 2026, the currency is INR, and detail rows are returned', r.v.posting_date === '2026-10-31' && r.v.period.name === 'Oct 2026' && r.v.currency === 'INR' && r.v.detail.length === 7, JSON.stringify(r.v.period))
ok('preview wrote nothing', (await val(db, `select count(*) from mfin.journal_entry where source_document_type = 'PAYROLL_RUN'`)) == 0 && (await val(db, `select count(*) from mfin.payroll_run_posting`)) == 0)
const pv = (await js(db, `mfin.fn_mfin_payroll_post_preview('${A1.run}', null, false)`)).v; ok('preview without detail has no detail key', !('detail' in pv))

// ───────── post ─────────
r = await js(db, `mfin.fn_mfin_payroll_post_run('${A1.run}')`)
ok('post: returns the posting, the journal, 7 lines, not already posted', !r.e && r.v.already_posted === false && r.v.line_count === 7 && n2(r.v.total_debit) === 177000 && /^JE-PAY-202610-[0-9a-f]{8}$/.test(r.v.journal_number), r.e ? r.e.message : JSON.stringify(r.v))
const je = r.v?.journal_entry_id
ok('journal: PAYROLL / PAYROLL_RUN / run id, rate 1, INR, POSTED, dated 31 Oct, Oct period, a batch', JSON.stringify(await q(db, `select source_module_code m, source_document_type t, (source_document_id = '${A1.run}') r, exchange_rate::int x, functional_currency_code c, transaction_currency_code tc, status_code s, journal_date::text d, (posting_batch_id is not null) b from mfin.journal_entry where id = '${je}'`))
   === '[{"m":"PAYROLL","t":"PAYROLL_RUN","r":true,"x":1,"c":"INR","tc":"INR","s":"POSTED","d":"2026-10-31","b":true}]')
ok('ACC-01: debits equal credits to the cent in the ledger itself', (await val(db, `select sum(debit_amount) = sum(credit_amount) and sum(debit_amount) = 177000 from mfin.journal_entry_line where journal_entry_id = '${je}'`)) === true)
ok('ACC-03: the credit to payroll payable equals the payslip net pay', (await val(db, `select sum(l.credit_amount) = (select net_pay from wfo.wfo_payslip where payslip_id = '${A1.slip}') from mfin.journal_entry_line l where l.journal_entry_id = '${je}' and l.account_id = '${AC.pay}'`)) === true)
ok('A6: the posting row and 7 detail rows exist; every detail row is linked to its journal line', (await val(db, `select count(*) from mfin.payroll_run_posting where run_id = '${A1.run}' and status = 'POSTED' and total_debit = total_credit and line_count = 7`)) == 1
   && (await val(db, `select count(*) from mfin.payroll_posting_line where journal_entry_line_id is not null`)) == 7 && (await val(db, `select count(*) from mfin.payroll_posting_line`)) == 7)
ok('ACC-04: credit by statutory code in the detail equals the effective deduction lines (EPF 12000, EPS 12000, PT 400, TDS 9625), the code inferred from config for EPF', JSON.stringify(await q(db, `select statutory_code c, sum(credit_amount)::int s from mfin.payroll_posting_line where line_role = 'STATUTORY_LIABILITY' group by 1 order by 1`)) === '[{"c":"EPF","s":12000},{"c":"EPS","s":12000},{"c":"PT","s":400},{"c":"TDS_192","s":9625}]'
   && (await val(db, `select code_inferred from mfin.v_payroll_effective_deduction where payslip_id = '${A1.slip}' and deduction_type = 'pf_employee'`)) === true)
ok('the effective code was never written back to the line (EPF line statutory_code is still null)', (await val(db, `select statutory_code is null from wfo.wfo_payslip_deduction where payslip_id = '${A1.slip}' and deduction_type = 'pf_employee'`)) === true)
const again = await js(db, `mfin.fn_mfin_payroll_post_run('${A1.run}')`)
ok('NEG-05: posting again returns already_posted = true and the same journal; exactly one journal exists', !again.e && again.v.already_posted === true && again.v.journal_entry_id === je && (await val(db, `select count(*) from mfin.journal_entry where source_document_id = '${A1.run}'`)) == 1)
r = await js(db, `mfin.fn_mfin_payroll_post_preview('${A1.run}')`); ok('preview after posting says POSTED', r.v.status === 'POSTED' && r.v.journal_entry_id === je)
r = await js(db, `mfin.fn_mfin_payroll_integration_errors(181)`); ok('integration errors does not list a posted run', !r.e && !r.v.some((x) => x.run_id === A1.run), r.e && r.e.message)

// ───────── NEG: the run itself ─────────
const D = await mkRun(db, { status: 'draft', slipStatus: 'draft' })
r = await js(db, `mfin.fn_mfin_payroll_post_run('${D.run}')`); ok('NEG-07: a draft run is refused: approve first (23514)', r.e && r.e.code === '23514' && /Approve the run before posting it/.test(r.e.message), r.e && r.e.message)

// NEG-02: a soft-closed period (November)
const Nov = await mkRun(db, { start: '2026-11-01', end: '2026-11-30' })
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Nov.run}')`); ok('NEG-02: posting into a soft-closed period is refused with the ledger\'s own message', r.e && /soft_closed/.test(r.e.message) && r.e.code === '22023', r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_post_preview('${Nov.run}')`); ok('... and the preview shows it as a blocking PERIOD error', r.v.status === 'BLOCKED' && r.v.errors.some((x) => x.code === 'PERIOD'), JSON.stringify(r.v.errors))
// NEG-03 / 04 / no entity
const Sec = await mkRun(db, { entity: LE_SEC }); r = await js(db, `mfin.fn_mfin_payroll_post_run('${Sec.run}')`); ok('NEG-03: an entity with only a SECONDARY book is refused (23514)', r.e && r.e.code === '23514' && /no active PRIMARY book/.test(r.e.message), r.e && r.e.message)
const Usd = await mkRun(db, { ccy: 'USD' }); r = await js(db, `mfin.fn_mfin_payroll_post_run('${Usd.run}')`); ok('NEG-04: a run in a currency other than the entity\'s is refused (23514)', r.e && r.e.code === '23514' && /entity's currency is INR/.test(r.e.message), r.e && r.e.message)
const NoE = await mkRun(db, { entity: null }); r = await js(db, `mfin.fn_mfin_payroll_post_run('${NoE.run}')`); ok('a run with no legal entity is refused and told how to fix it', r.e && r.e.code === '23514' && /no legal entity.*generate it again/.test(r.e.message), r.e && r.e.message)
// NEG-01: nothing mapped for the USD entity: every missing mapping is listed ONCE
const Um = await mkRun(db, { entity: LE_USD, ccy: 'USD' }); r = await js(db, `mfin.fn_mfin_payroll_post_run('${Um.run}')`)
ok('NEG-01: all missing mappings are listed in one message (23514), each once', r.e && r.e.code === '23514' && /SALARY_EXPENSE/.test(r.e.message) && /PAYROLL_PAYABLE/.test(r.e.message) && /STATUTORY_LIABILITY EPF/.test(r.e.message) && (r.e.message.match(/SALARY_EXPENSE/g) || []).length === 1, r.e && r.e.message)
// statutory code missing, stale totals, precision
const Uc = await mkRun(db, { uncodedPf: true }); r = await js(db, `mfin.fn_mfin_payroll_post_run('${Uc.run}')`); ok('a statutory line with no code anywhere BLOCKS posting and says why', r.e && r.e.code === '23514' && /no statutory code \(type: pf_employee\)/.test(r.e.message), r.e && r.e.message)
const St = await mkRun(db, { net: 100 }); r = await js(db, `mfin.fn_mfin_payroll_post_run('${St.run}')`); ok('payslip totals out of date are refused with the fix', r.e && r.e.code === '23514' && /Payslip totals are out of date/.test(r.e.message), r.e && r.e.message)
const Pr = await mkRun(db); await db.exec(`update wfo.wfo_payslip_deduction set amount = 9625.005 where payslip_id = '${Pr.slip}' and deduction_type = 'tds'`)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Pr.run}')`); ok('amounts with more than two decimals are refused', r.e && /more than two decimals/.test(r.e.message), r.e && r.e.message)
// posting date rules
const Dt = await mkRun(db, { start: '2026-12-01', end: '2026-12-31' })
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Dt.run}', '2026-12-30')`); ok('a posting date other than the period end needs a reason', r.e && r.e.code === '23514' && /needs a reason/.test(r.e.message), r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Dt.run}', '2026-11-30', 'late')`); ok('a posting date before the period start is refused', r.e && /cannot be before the payroll period starts/.test(r.e.message), r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Dt.run}', '2026-12-30', 'Paid early; accrue on the 30th')`)
ok('a dated posting with a reason posts and records the reason', !r.e && r.v.posting_date === '2026-12-30' && (await val(db, `select date_reason from mfin.payroll_run_posting where run_id = '${Dt.run}'`)) === 'Paid early; accrue on the 30th', r.e && r.e.message)
// account re-checked at posting time (an account changed after it was mapped)
const Ac = await mkRun(db, { start: '2027-01-01', end: '2027-01-31' }); await db.exec(`update mfin.account set project_required = true where id = '${AC.sal}'`)
r = await js(db, `mfin.fn_mfin_payroll_post_preview('${Ac.run}')`); ok('an account that now needs a project is refused at posting time (ACCOUNT_REFUSED)', r.v.status === 'BLOCKED' && r.v.errors.some((x) => x.code === 'ACCOUNT_REFUSED' && /project/.test(x.message)), JSON.stringify(r.v.errors))
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Ac.run}')`); ok('... and post raises with the same sentence', r.e && r.e.code === '23514' && /project/.test(r.e.message)); await db.exec(`update mfin.account set project_required = false where id = '${AC.sal}'`)
// partial mapping: one role inactive
await as(db, HR); await db.exec(`update mfin.payroll_account_map set status = 'INACTIVE' where legal_entity_id = '${LE_IN}' and statutory_code = 'PT'`)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Ac.run}')`); ok('NEG-01: one statutory role unmapped is listed by code (23514)', r.e && r.e.code === '23514' && /STATUTORY_LIABILITY PT/.test(r.e.message) && !/SALARY_EXPENSE/.test(r.e.message), r.e && r.e.message)
await db.exec(`update mfin.payroll_account_map set status = 'ACTIVE' where legal_entity_id = '${LE_IN}' and statutory_code = 'PT'`).catch(() => {})
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Ac.run}')`)
if (r.e) { /* an INACTIVE history row cannot be reactivated: save a fresh mapping instead */ await db.exec(`insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, statutory_code, account_id, created_by, updated_by) values (181, '${LE_IN}', 'STATUTORY_LIABILITY', 'PT', '${AC.pt}', '${HR}', '${HR}')`); r = await js(db, `mfin.fn_mfin_payroll_post_run('${Ac.run}')`) }
ok('with the mapping restored the run posts', !r.e && r.v.already_posted === false, r.e && r.e.message)

// ───────── exclusions ─────────
const Ex = await mkRun(db, { start: '2026-12-01', end: '2026-12-31' })
r = await js(db, `mfin.fn_mfin_payroll_exclude_run('${Ex.run}', '  ')`); ok('exclusion needs a reason', r.e && r.e.code === '23514')
r = await js(db, `mfin.fn_mfin_payroll_exclude_run('${Ex.run}', 'Test run, never to be posted')`); ok('exclude a run from the ledger', !r.e && r.v.excluded === true, r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${Ex.run}')`); ok('NEG-08: posting an excluded run is refused with the recorded reason', r.e && r.e.code === '23514' && /excluded from the ledger: Test run, never to be posted/.test(r.e.message), r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_post_preview('${Ex.run}')`); ok('preview of an excluded run says EXCLUDED with the reason', r.v.status === 'EXCLUDED' && r.v.reason === 'Test run, never to be posted')
r = await js(db, `mfin.fn_mfin_payroll_exclude_run('${Ex.run}', 'again')`); ok('excluding twice is refused (23505)', r.e && r.e.code === '23505')
r = await js(db, `mfin.fn_mfin_payroll_exclude_run('${A1.run}', 'oops')`); ok('a posted run cannot be excluded', r.e && r.e.code === '23514' && /already posted/.test(r.e.message), r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_integration_errors(181)`)
ok('integration errors: lists unposted approved runs with their errors, not posted or excluded ones; ready flag is right', !r.e && !r.v.some((x) => x.run_id === Ex.run || x.run_id === A1.run || x.run_id === D.run) && r.v.find((x) => x.run_id === Sec.run).ready === false
   && r.v.find((x) => x.run_id === Nov.run).errors.some((x) => x.code === 'PERIOD') && r.v.find((x) => x.run_id === Um.run).errors.some((x) => x.code === 'MAPPING_MISSING'), r.e ? r.e.message : JSON.stringify(r.v.map((x) => [x.status, x.ready])))
r = await js(db, `mfin.fn_mfin_payroll_integration_errors(181, '2026-11-01')`); ok('integration errors can be limited to one month', !r.e && r.v.length === 1 && r.v[0].run_id === Nov.run, r.e && r.e.message)

// ───────── NEG-09: the lock after posting ─────────
let lk = await err(db, `update wfo.wfo_payslip_deduction set amount = 1 where payslip_id = '${A1.slip}' and deduction_type = 'tds'`)
ok('NEG-09: editing a deduction line of a posted run is refused with the fix', lk && /locked because the run is posted to the ledger\. Reverse the posting first/.test(lk.message), lk && lk.message)
lk = await err(db, `insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, deduction_type, component_label, amount) values ('${A1.slip}', 181, 'other', 'x', 5)`); ok('... adding a line is refused', lk && /locked because the run is posted/.test(lk.message))
lk = await err(db, `delete from wfo.wfo_payslip_deduction where payslip_id = '${A1.slip}'`); ok('... deleting lines is refused', lk && /locked because the run is posted/.test(lk.message))
lk = await err(db, `update wfo.wfo_payslip_earning set amount = 1 where payslip_id = '${A1.slip}'`); ok('... and so are earning lines', lk && /locked because the run is posted/.test(lk.message))
await db.exec(`set role authenticated`)
lk = await err(db, `update wfo.wfo_payslip_deduction set amount = 1 where payslip_id = '${A1.slip}' and deduction_type = 'tds'`); ok('the lock works for an authenticated caller (the helper is the one function granted to it)', lk && /locked because the run is posted/.test(lk.message), lk && lk.message)
lk = await err(db, `update wfo.wfo_payslip_deduction set amount = amount where payslip_id = '${D.slip}' and deduction_type = 'tds'`); ok('a draft run (not posted) can still be edited by an authenticated caller', !lk, lk && lk.message)
await db.exec('reset role')
lk = await err(db, `update wfo.wfo_payslip set status = 'published' where payslip_id = '${A1.slip}'`); ok('the existing published-payslip rule is unchanged (lines of a published payslip)', !lk)
lk = await err(db, `update wfo.wfo_payslip_deduction set amount = amount where payslip_id = '${A1.slip}' and deduction_type = 'tds'`); ok('... published check still fires first (message)', lk && /published payslip/.test(lk.message), lk && lk.message); await db.exec(`update wfo.wfo_payslip set status = 'approved' where payslip_id = '${A1.slip}'`)

// ───────── immutability of the audit tables ─────────
lk = await err(db, `update mfin.payroll_run_posting set total_debit = 1, total_credit = 1 where run_id = '${A1.run}'`); ok('a posting row cannot be edited', lk && /cannot be edited/.test(lk.message), lk && lk.message)
lk = await err(db, `delete from mfin.payroll_run_posting where run_id = '${A1.run}'`); ok('a posting row cannot be deleted', lk && /never deleted/.test(lk.message))
lk = await err(db, `update mfin.payroll_posting_line set debit_amount = 0`); ok('a detail row cannot be edited', lk && /never changed or deleted/.test(lk.message))
lk = await err(db, `delete from mfin.payroll_posting_line`); ok('a detail row cannot be deleted', lk && /never changed or deleted/.test(lk.message))
lk = await err(db, `update mfin.payroll_run_posting set status = 'REVERSED' where run_id = '${A1.run}'`); ok('marking REVERSED without the reversal columns is refused', lk && /cannot be edited/.test(lk.message))
lk = await err(db, `delete from mfin.journal_entry where id = '${je}'`); ok('the ledger\'s own rule still protects the journal (live guard)', lk && /posted and cannot be deleted/.test(lk.message))

// ───────── reversal ─────────
await as(db, HR)
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${A1.run}', '2026-10-31', ' ')`); ok('reversal needs a reason (23514)', r.e && r.e.code === '23514')
await db.exec(`update wfo.wfo_payroll_run set status = 'processed' where run_id = '${A1.run}'`)
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${A1.run}', '2026-10-31', 'Wrong month')`); ok('a published (processed) run cannot be reversed; the message says use an adjustment run', r.e && r.e.code === '23514' && /adjustment run/.test(r.e.message), r.e && r.e.message)
await db.exec(`update wfo.wfo_payroll_run set status = 'processing' where run_id = '${A1.run}'`)
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${Nov.run}', '2026-11-30', 'x')`); ok('a run with no posting has nothing to reverse (P0002)', r.e && r.e.code === 'P0002')
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${A1.run}', '2026-10-31', 'Wrong month')`)
ok('reverse: posts a reversal journal (-REV) and marks the posting REVERSED with who, when and why', !r.e && /-REV$/.test(r.v.reversal_journal_number) && (await val(db, `select status || '|' || reversal_reason || '|' || (reversed_by = '${HR}') from mfin.payroll_run_posting where run_id = '${A1.run}' and id = '${r.v.posting_id}'`)) === 'REVERSED|Wrong month|true', r.e && r.e.message)
ok('ACC-09: original plus reversal nets every account to zero', (await val(db, `select count(*) from (select l.account_id, sum(l.debit_amount - l.credit_amount) s from mfin.journal_entry_line l join mfin.journal_entry j on j.id = l.journal_entry_id where j.source_document_id = '${A1.run}' group by 1) x where s <> 0`)) == 0)
ok('the original journal is linked to its reversal and still exists', (await val(db, `select reversal_journal_entry_id is not null from mfin.journal_entry where id = '${je}'`)) === true)
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${A1.run}', '2026-10-31', 'again')`); ok('reversing again: no active posting (P0002)', r.e && r.e.code === 'P0002')
lk = await err(db, `update wfo.wfo_payslip_deduction set amount = amount where payslip_id = '${A1.slip}' and deduction_type = 'tds'`); ok('after the reversal the run\'s lines are editable again', !lk, lk && lk.message)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${A1.run}')`)
ok('after a reversal the run can be posted again: a NEW journal; three journals now exist for the run (original, reversal, new)', !r.e && r.v.already_posted === false && r.v.journal_entry_id !== je && (await val(db, `select count(*) from mfin.journal_entry where source_document_id = '${A1.run}'`)) == 3
   && (await val(db, `select count(*) from mfin.payroll_run_posting where run_id = '${A1.run}' and status = 'POSTED'`)) == 1, r.e && r.e.message)

// ───────── privileges and organizations ─────────
await as(db, VIEWER); r = await js(db, `mfin.fn_mfin_payroll_post_preview('${A1.run}')`); ok('a viewer (READ only) can preview', !r.e, r.e && r.e.message)
r = await js(db, `mfin.fn_mfin_payroll_post_run('${A1.run}')`); ok('NEG-24: a viewer cannot post (42501)', r.e && r.e.code === '42501')
r = await js(db, `mfin.fn_mfin_payroll_exclude_run('${A1.run}', 'x')`); ok('NEG-24: a viewer cannot exclude (42501)', r.e && r.e.code === '42501')
r = await js(db, `mfin.fn_mfin_payroll_reverse_posting('${A1.run}', '2026-10-31', 'x')`); ok('NEG-24: a viewer cannot reverse (42501)', r.e && r.e.code === '42501')
await as(db, NOPE); r = await js(db, `mfin.fn_mfin_payroll_post_preview('${A1.run}')`); ok('NEG-24: a user with no privilege cannot preview (42501)', r.e && r.e.code === '42501')
r = await js(db, `mfin.fn_mfin_payroll_integration_errors(181)`); ok('NEG-24: ... nor list integration errors (42501)', r.e && r.e.code === '42501')
await as(db, HR, 182)
for (const [fn, call] of [['preview', `mfin.fn_mfin_payroll_post_preview('${A1.run}')`], ['post', `mfin.fn_mfin_payroll_post_run('${A1.run}')`], ['reverse', `mfin.fn_mfin_payroll_reverse_posting('${A1.run}', '2026-10-31', 'x')`], ['exclude', `mfin.fn_mfin_payroll_exclude_run('${A1.run}', 'x')`], ['integration errors', `mfin.fn_mfin_payroll_integration_errors(181)`]]) {
  r = await js(db, call); ok(`NEG-23: ${fn} from another organization is refused (42501)`, r.e && r.e.code === '42501', r.e && r.e.message)
}
await as(db, HR); r = await js(db, `mfin.fn_mfin_payroll_post_preview('${u(9999)}')`); ok('an unknown run is P0002', r.e && r.e.code === 'P0002')

// ───────── VERIFY ─────────
const ver = await val(db, V.replace(/^(\s*--.*\n)+/, '').split(/;\s*\n/)[0])
ok('VERIFY after: ledger row, 4 tables, 10 new functions, only the 6 user functions granted, nothing for anon, RLS on, both guard triggers, lock changed and still invoker',
   ver.ledger === 1 && ver.tables === 4 && ver.functions.length === 10 && ver.grants.auth_user_fns.length === 6 && ver.grants.anon_any_new_fn === 0 && ver.grants.auth_internal_fn === 0 && ver.grants.table_select_auth_or_anon === 0
   && ver.rls.length === 3 && ver.rls.every((x) => x.rls === true) && ver.triggers.length === 2 && ver.lock.secdef === false && ver.lock.changed === true && ver.lock.cfg === null && ver.helpers.every((h) => h.md5_matches === true), JSON.stringify(ver).slice(0, 700))
ok('VERIFY: policies are restrictive on all three tables', ver.policies.length === 5 && ver.policies.every((p) => p.permissive === 'RESTRICTIVE'), JSON.stringify(ver.policies))

// ───────── rollback ─────────
e = await err(db, R); ok('rollback is REFUSED while posting rows exist (the audit trail of posted journals)', e && /posting or exclusion rows exist/.test(e.message), e && e.message)
const clean = await stand(); e = await err(clean, F); ok('(a clean copy) applies', !e, e && e.message)
await clean.exec(`insert into supabase_migrations.schema_migrations values ('20261119077000', 'payroll_salary_payments')`); e = await err(clean, R); ok('rollback is refused once a later payroll file is applied', e && /later payroll file/.test(e.message), e && e.message)
await clean.exec(`delete from supabase_migrations.schema_migrations where version = '20261119077000'`)
e = await err(clean, R); ok('rollback runs on a clean copy', !e, e && e.message)
ok('rollback restores wfo.check_payslip_lock to the exact live md5 and drops tables, view and functions and the ledger row', (await val(clean, `select md5(prosrc) from pg_proc where proname = 'check_payslip_lock'`)) === LOCK_MD5
   && (await val(clean, `select count(*) from pg_class where relnamespace = 'mfin'::regnamespace and relname like 'payroll_run_posting%'`)) == 0 && (await val(clean, `select to_regclass('mfin.v_payroll_effective_deduction') is null`)) === true
   && (await val(clean, `select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname like 'fn_mfin_payroll_p%' or proname in ('fn_mfin_payroll_build_lines','fn_mfin_payroll_run_is_posted','fn_mfin_payroll_exclude_run','fn_mfin_payroll_integration_errors')`)) == 0
   && (await val(clean, `select count(*) from supabase_migrations.schema_migrations where version = '20261119076000'`)) == 0)
e = await err(clean, `select 1`); e = await err(clean, F); ok('applies again after the rollback', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

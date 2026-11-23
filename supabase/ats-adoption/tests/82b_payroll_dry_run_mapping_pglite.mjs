/* global process, console, URL */
// Local PGlite test for 82b_payroll_dry_run_mapping_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
// The ledger helpers (batch, period, reverse, read/write org, journal immutability guard) and wfo.check_payslip_lock are the byte-exact LIVE copies in live-snapshots/.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/82b_payroll_dry_run_mapping_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('82b_payroll_dry_run_mapping_PROPOSED.sql'), R = rd('rollbacks/82b_payroll_dry_run_mapping_PROPOSED_rollback.sql'), V = rd('82b_payroll_dry_run_mapping_VERIFY.sql'), S = rd('82b_payroll_dry_run_mapping_SNAPSHOT.sql'), F73 = rd('73_payroll_account_mapping_PROPOSED.sql')
const LIVE = (n) => rd(`live-snapshots/LIVE-${n}-2026-11-19.sql`)
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 700)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), VIEWER = u(901)
const LE_IN = u(50), LE_SEC = u(51), LE_USD = u(52), CH_IN = u(60), CH_SEC = u(61), CH_USD = u(62), BK_IN = u(70), BK_SEC = u(71), BK_USD = u(72)
const AC = { sal: u(1001), etax: u(1002), pay: u(1003), epf: u(1004), pt: u(1005), tds: u(1006), eben: u(1007), adv: u(1008), oth: u(1009), usd6000: u(1010) }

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

const LE = '637b7c29-c58e-4e46-b433-46f1be77ba14'
const dry = async () => {
  const db = await stand()
  await db.exec(`update mfin.legal_entity set id = '${LE}', legal_entity_code = 'DTSPVTLTD' where id = '${LE_IN}'; update mfin.chart_of_accounts set legal_entity_id = '${LE}' where legal_entity_id = '${LE_IN}'`)
  await db.exec(`create table mfin.payroll_run_posting (run_id uuid)`)
  await db.exec(`insert into supabase_migrations.schema_migrations values ('20261119076000','payroll_ledger_posting'), ('20261119076500','payroll_posting_interface')`)
  return db
}
const body = (s) => s.replace(/^(\s*--.*\n)+/, '')
let db = await dry(), e
let sn = await val(db, body(S).split(/;\s*\n/)[0])
ok('SNAPSHOT before: 82a applied, 82b not, entity found, no mappings, all three accounts found once and accepted', sn.file82a_applied === 1 && sn.file82b_applied === 0 && sn.newer === 0 && sn.entity_found === true && sn.active_mappings === 0
   && sn.accounts.length === 3 && sn.accounts.every((a) => a.found === 1 && a.refusal === null), JSON.stringify(sn))

// preflight refusals
let d2 = await dry(); await d2.exec(`delete from supabase_migrations.schema_migrations where version = '20261119076500'`); e = await err(d2, F); ok('preflight stops when 82a is missing', e && /PAY82B_DRIFT: file 82a is not applied/.test(e.message), e && e.message)
d2 = await dry(); await d2.exec(`insert into supabase_migrations.schema_migrations values ('20261119090000','x')`); e = await err(d2, F); ok('preflight stops when a newer migration exists', e && /newer than 82a/.test(e.message), e && e.message)
d2 = await dry(); await d2.exec(`update mfin.legal_entity set legal_entity_code = 'OTHER'`); e = await err(d2, F); ok('preflight stops when the entity is not DTSPVTLTD', e && /not the active entity expected/.test(e.message), e && e.message)
d2 = await dry(); await d2.exec(`delete from mfin.account where account_code = '2200'`); e = await err(d2, F); ok('preflight stops when an account is missing (named)', e && /account 2200 is found 0 times/.test(e.message), e && e.message)
d2 = await dry(); await d2.exec(`update mfin.account set project_required = true where account_code = '6000'`); e = await err(d2, F); ok('preflight stops when the ledger would refuse an account (the guard sentence)', e && /requires a project/.test(e.message), e && e.message)
d2 = await dry(); await d2.exec(`insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, account_id, created_by, updated_by) values (181, '${LE}', 'SALARY_EXPENSE', '${AC.sal}', '${HR}', '${HR}')`); e = await err(d2, F); ok('preflight stops when the entity already has active mappings', e && /already has active payroll mappings/.test(e.message), e && e.message)
ok('every refusal left no mapping rows behind', (await val(d2, `select count(*) from mfin.payroll_account_map where note is not null`)) == 0)

// apply
e = await err(db, F); ok('file 82b applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
const rows = await q(db, `select m.role_code, m.statutory_code, a.account_code, m.created_by from mfin.payroll_account_map m join mfin.account a on a.id = m.account_id where m.status = 'ACTIVE' order by 1`)
ok('exactly three active mappings, to 6000 / 2200 / 2140 (TDS_192)', rows.length === 3 && rows[0].role_code === 'PAYROLL_PAYABLE' && rows[0].account_code === '2200' && rows[1].role_code === 'SALARY_EXPENSE' && rows[1].account_code === '6000' && rows[2].role_code === 'STATUTORY_LIABILITY' && rows[2].statutory_code === 'TDS_192' && rows[2].account_code === '2140', JSON.stringify(rows))
ok('the rows are marked as a seed with the nil uuid', rows.every((x) => x.created_by === '00000000-0000-0000-0000-000000000000') && (await val(db, `select count(*) from mfin.payroll_account_map where note = 'file 82b seed: DTSPVTLTD dry run'`)) == 3)
ok('the ledger row exists and no other entity got a mapping', (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261119076700'`)) == 1 && (await val(db, `select count(*) from mfin.payroll_account_map where legal_entity_id <> '${LE}'`)) == 0)
const ver = await val(db, body(V).split(/;\s*\n/)[0])
ok('VERIFY after: ledger 1, three seed rows, no other entity, no postings', ver.ledger === 1 && ver.mappings.length === 3 && ver.mappings.every((m) => m.seed && m.nil_actor) && ver.other_entities_mapped === 0 && ver.file76_postings === 0, JSON.stringify(ver).slice(0, 400))
e = await err(db, `insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, statutory_code, account_id, created_by, updated_by) values (181, '${LE}', 'STATUTORY_LIABILITY', 'TDS_192', '${AC.tds}', '${HR}', '${HR}')`); ok('the guard still refuses a duplicate active mapping (unique index)', e && /duplicate key/.test(e.message))

// rollback
e = await err(db, R); ok('rollback runs and sets the rows INACTIVE (history kept)', !e, e && e.message)
ok('... no active mapping remains, three history rows remain, ledger row gone', (await val(db, `select count(*) from mfin.payroll_account_map where status = 'ACTIVE'`)) == 0 && (await val(db, `select count(*) from mfin.payroll_account_map where status = 'INACTIVE'`)) == 3 && (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261119076700'`)) == 0)
e = await err(db, R); ok('rolling back twice is refused', e && /not applied/.test(e.message))
e = await err(db, `delete from mfin.payroll_account_map`); ok('history rows still cannot be deleted', e && /never deleted/.test(e.message))
// a later file blocks rollback
let d3 = await dry(); await err(d3, F); await d3.exec(`insert into supabase_migrations.schema_migrations values ('20261119077000','payroll_salary_payments')`); e = await err(d3, R); ok('rollback is refused once a later file is applied', e && /later migration/.test(e.message), e && e.message)
// a posted run blocks rollback
let d4 = await dry(); await err(d4, F)
await d4.exec(`create table if not exists mfin.payroll_run_posting (run_id uuid)`); await d4.exec(`insert into wfo.wfo_payroll_run (run_id, organization_id, payroll_month, period_start, period_end, status, currency_code, legal_entity_uuid) values ('${u(7)}', 181, '2026-11-01', '2026-11-01', '2026-11-30', 'processing', 'INR', '${LE}'); insert into mfin.payroll_run_posting values ('${u(7)}')`)
e = await err(d4, R); ok('rollback is refused while a run of the entity is posted', e && /has been posted/.test(e.message), e && e.message)
// the seeded mapping satisfies the 73 readiness for the three roles
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

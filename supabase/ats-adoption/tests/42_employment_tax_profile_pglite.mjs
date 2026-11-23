/* global process, console, URL */
// Local PGlite test for 42_employment_tax_profile_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY files, on a STAND-IN schema (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/42_employment_tax_profile_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const FILE = rd('42_employment_tax_profile_PROPOSED.sql'), ROLL = rd('rollbacks/42_employment_tax_profile_PROPOSED_rollback.sql'), SNAP = rd('42_employment_tax_profile_SNAPSHOT.sql'), VERI = rd('42_employment_tax_profile_VERIFY.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0])[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* no transaction was open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`

async function fresh({ ledger41 = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema supabase_migrations;
    grant usage on schema wfo, admin to anon, authenticated;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${ledger41 ? `insert into supabase_migrations.schema_migrations values ('20261112100000', 'currency_legal_entity_foundation');` : ''}
    create table admin.organization (organization_id bigint primary key);
    insert into admin.organization values (180), (181);
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint not null, employee_number text, employment_type text, first_name text default 'F', last_name text default 'L', employment_status text default 'active', updated_at timestamptz default now());
    insert into wfo.wfo_employee (employee_id, organization_id, employee_number, employment_type, updated_at) values ('${u(1)}',181,'E1','employee',now()), ('${u(2)}',181,'E2','contractor',now()), ('${u(3)}',181,'E3','intern',now()), ('${u(4)}',180,'E4',null,now()), ('${u(5)}',180,'E5',' Employee ',now());
    -- the real tables, as file 27 (20261102100000) created them
    create table wfo.wfo_employee_bank_account (
      bank_account_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null references wfo.wfo_employee (employee_id),
      account_holder_name text not null, bank_name text not null, branch text, ifsc text not null, account_number_enc bytea not null, account_last4 text not null, number_fingerprint text,
      status boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now(), created_by_auth_user_id uuid, updated_by_auth_user_id uuid,
      constraint wfo_employee_bank_account_ifsc_check check (ifsc ~ '^[A-Z]{4}0[A-Z0-9]{6}$'), constraint wfo_employee_bank_account_last4_check check (char_length(account_last4) = 4));
    create unique index ux_wfo_employee_bank_account_active on wfo.wfo_employee_bank_account (employee_id) where status;
    create table wfo.wfo_employee_tax_profile (
      tax_profile_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null unique references wfo.wfo_employee (employee_id),
      pan_enc bytea, pan_last4 text, tax_regime text, status boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
      created_by_auth_user_id uuid, updated_by_auth_user_id uuid,
      constraint wfo_employee_tax_profile_regime_check check (tax_regime in ('old', 'new')), constraint wfo_employee_tax_profile_last4_check check (pan_last4 is null or char_length(pan_last4) = 4));
    alter table wfo.wfo_employee_bank_account enable row level security; alter table wfo.wfo_employee_tax_profile enable row level security;
    revoke all on table wfo.wfo_employee_bank_account from public, anon, authenticated; revoke all on table wfo.wfo_employee_tax_profile from public, anon, authenticated;
    grant select (bank_account_id, organization_id, employee_id, account_holder_name, bank_name, branch, ifsc, account_last4, status, created_at, updated_at, created_by_auth_user_id, updated_by_auth_user_id) on wfo.wfo_employee_bank_account to authenticated;
    grant select (tax_profile_id, organization_id, employee_id, pan_last4, tax_regime, status, created_at, updated_at, created_by_auth_user_id, updated_by_auth_user_id) on wfo.wfo_employee_tax_profile to authenticated;
    insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, ifsc, account_number_enc, account_last4) values (181, '${u(1)}', 'A', 'HDFC', 'HDFC0001234', '\\x01', '4821');
    insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, pan_enc, pan_last4, tax_regime, created_at) values (181, '${u(1)}', '\\x02', '234C', 'new', '2026-04-01'), (181, '${u(2)}', '\\x02', '999F', 'old', '2026-05-02');
  `)
  return db
}

let db = await fresh()
const before = await q(db, SNAP)
let e = await err(db, FILE)
ok('file 42 applies', !e, e && e.message)
if (e) process.exit(1)
ok('snapshot: every count and md5 of the untouched columns is identical before and after', JSON.stringify(before) === JSON.stringify(await q(db, SNAP)))
const wt = Object.fromEntries((await q(db, `select employee_number n, worker_type w from wfo.wfo_employee`)).map((r) => [r.n, r.w]))
ok('worker_type backfilled only for exact employee / contractor (trimmed, case-insensitive); intern and NULL stay NULL', wt.E1 === 'employee' && wt.E2 === 'contractor' && wt.E3 === null && wt.E4 === null && wt.E5 === 'employee', JSON.stringify(wt))
const tp = await q(db, `select country_code c, effective_from::text f, effective_to t from wfo.wfo_employee_tax_profile order by pan_last4`)
ok('existing tax rows: country IN, period from the creation date, open', tp.length === 2 && tp.every((r) => r.c === 'IN' && r.t === null) && tp[0].f === '2026-04-01', JSON.stringify(tp))
ok('existing bank row: country IN', (await val(db, `select country_code from wfo.wfo_employee_bank_account`)) === 'IN')

// tax profile rules
const ins = (emp, f, to, cols = '', vals = '') => `insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, effective_from, effective_to, status${cols}) values (181, '${emp}', '${f}', ${to ? `'${to}'` : 'null'}, true${vals})`
e = await err(db, ins(u(1), '2026-11-01', null, ", country_code, filing_status", ", 'US', 'hoh'"))
ok('a second OPEN row for the same employee is refused (the overlap trigger answers first, the open-row index is the backstop)', e && (e.code === '23514' || e.code === '23505'), e && e.message)
await db.exec(`update wfo.wfo_employee_tax_profile set effective_to = '2026-10-31' where employee_id = '${u(1)}'`)
e = await err(db, ins(u(1), '2026-11-01', null, ", country_code, filing_status, w4_step2_multiple_jobs, w4_dependents_amount, state_code, state_election_percent", ", 'US', 'hoh', true, 2000, 'AZ', 2"))
ok('after ending the old period, a US row (Head of Household, multiple jobs, dependents, Arizona A-4 election) is accepted', !e, e && e.message)
e = await err(db, ins(u(1), '2026-10-15', '2026-10-20', ", country_code, filing_status", ", 'US', 'single'"))
ok('a period overlapping an existing one is refused 23514', e && e.code === '23514' && /already covers part of that period/.test(e.message), e && e.message)
e = await err(db, ins(u(2), '2026-12-01', '2026-11-01'))
ok('an end before its start is refused 23514', e && e.code === '23514', e && e.message)
await db.exec(`update wfo.wfo_employee_tax_profile set effective_to = '2026-11-30' where employee_id = '${u(2)}'`)
e = await err(db, ins(u(2), '2026-12-01', null, ", country_code, filing_status, state_code, state_election_percent", ", 'US', 'single', 'CA', 0"))
ok('another US state is accepted with no schema change (generic state_code and election)', !e, e && e.message)
e = await err(db, `insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, effective_from, country_code, pan_enc, pan_last4, filing_status) values (181, '${u(4)}', '2026-11-01', 'US', '\\x03', '1234', 'single')`)
ok('a US row that carries a PAN is refused (shapes stay apart)', e && e.code === '23514' && /country_shape/.test(e.message), e && e.message)
e = await err(db, `insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, effective_from, country_code, tax_regime, filing_status) values (181, '${u(4)}', '2026-11-01', 'IN', 'new', 'single')`)
ok('an India row that carries a W-4 field is refused', e && e.code === '23514', e && e.message)
e = await err(db, ins(u(4), '2026-11-01', null, ", country_code, filing_status", ", 'US', 'widow'"))
ok('an unknown filing status is refused', e && e.code === '23514', e && e.message)
e = await err(db, ins(u(4), '2026-11-01', null, ", country_code, filing_status, state_election_percent", ", 'US', 'single', 150"))
ok('an election above 100 percent is refused (no allowed value is hard-coded, only the range)', e && e.code === '23514', e && e.message)
e = await err(db, `insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, pan_enc, pan_last4, tax_regime) values (180, '${u(4)}', '\\x02', '5555', 'new')`)
ok('the OLD India save path (no country, no period) still inserts: defaults IN and today', !e && (await val(db, `select country_code || effective_from::text from wfo.wfo_employee_tax_profile where employee_id = '${u(4)}'`)).startsWith('IN'), e && e.message)

// bank rules
e = await err(db, `insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, country_code, routing_number_enc, routing_last4, account_type, account_number_enc, account_last4) values (181, '${u(2)}', 'B', 'Chase', 'US', '\\x04', '0021', 'checking', '\\x05', '7731')`)
ok('a US bank row (routing + type, no IFSC) is accepted', !e, e && e.message)
e = await err(db, `insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, country_code, account_number_enc, account_last4) values (181, '${u(3)}', 'C', 'Chase', 'US', '\\x05', '1111')`)
ok('a US bank row without routing number and account type is refused', e && e.code === '23514', e && e.message)
e = await err(db, `insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, country_code, account_number_enc, account_last4) values (181, '${u(3)}', 'C', 'HDFC', 'IN', '\\x05', '1111')`)
ok('an India bank row without an IFSC is refused', e && e.code === '23514', e && e.message)
e = await err(db, `insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, ifsc, account_number_enc, account_last4) values (180, '${u(4)}', 'D', 'SBI', 'SBIN0001234', '\\x06', '9999')`)
ok('the OLD India bank save path (no country) still inserts', !e, e && e.message)

// privileges: readable masked columns, never ciphertext
await db.exec('set role authenticated')
let rd2 = await err(db, `select routing_last4, account_type, country_code from wfo.wfo_employee_bank_account`)
ok('authenticated can read the last four and the account type', !rd2, rd2 && rd2.message)
rd2 = await err(db, `select routing_number_enc from wfo.wfo_employee_bank_account`)
ok('authenticated cannot read the encrypted routing number', rd2 && /permission denied/.test(rd2.message), rd2 && rd2.message)
rd2 = await err(db, `select pan_enc from wfo.wfo_employee_tax_profile`)
ok('authenticated cannot read the encrypted PAN', rd2 && /permission denied/.test(rd2.message))
rd2 = await err(db, `select * from wfo.wfo_profile_completion_policy`)
ok('authenticated cannot read the completion policy table directly', rd2 && /permission denied/.test(rd2.message))
rd2 = await err(db, `insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, effective_from) values (181, '${u(5)}', '2026-11-01')`)
ok('authenticated cannot write the tax profile table', rd2 && /permission denied/.test(rd2.message))
await db.exec('reset role')
// completion policy
e = await err(db, `insert into wfo.wfo_profile_completion_policy (organization_id, item_code) values (181, 'bank'), (181, 'tax_profile')`)
ok('completion policy rows insert; (organization, item) is unique', !e && !!(await err(db, `insert into wfo.wfo_profile_completion_policy (organization_id, item_code) values (181, 'bank')`)), e && e.message)
e = await err(db, `insert into wfo.wfo_profile_completion_policy (organization_id, item_code) values (181, 'optional_allowance')`)
ok('an optional allowance can never be a completion item', e && e.code === '23514')
let verr = null
for (const stmt of VERI.split(/;\s*\n/).map((s) => s.trim()).filter((s) => /^(select|--)/im.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('VERIFY ERR', x.message) } }
ok('every VERIFY statement runs', !verr)
const dupOpen = await q(db, `select employee_id from wfo.wfo_employee_tax_profile where status and effective_to is null group by 1 having count(*) > 1`)
ok('VERIFY block 3: no employee has two open rows', dupOpen.length === 0)

// drift and rollback
e = await err(db, FILE); ok('re-applying is refused (ledger)', e && /C5_DRIFT: ledger row 20261112110000/.test(e.message), e && e.message)
e = await err(db, ROLL); ok('rollback refuses while history or US rows exist', e && /C5_ROLLBACK_DATA/.test(e.message), e && e.message)
await db.exec(`delete from wfo.wfo_profile_completion_policy; delete from wfo.wfo_employee_tax_profile where employee_id in ('${u(1)}','${u(2)}') and (country_code = 'US' or effective_to is not null);
  update wfo.wfo_employee_tax_profile set effective_to = null where employee_id in ('${u(1)}','${u(2)}'); delete from wfo.wfo_employee_bank_account where country_code = 'US'`)
await db.exec(`delete from wfo.wfo_employee_tax_profile where employee_id = '${u(4)}'; delete from wfo.wfo_employee_bank_account where employee_id = '${u(4)}'`)
e = await err(db, ROLL); ok('rollback runs once nothing entered after file 42 is left', !e, e && e.message)
ok('after rollback: new columns, trigger, table gone; unique constraint and NOT NULL ifsc back; ledger row removed',
  (await val(db, `select count(*) from information_schema.columns where table_schema='wfo' and column_name in ('worker_type','country_code','effective_from','routing_number_enc','filing_status')`)) == 0 &&
  (await val(db, `select to_regclass('wfo.wfo_profile_completion_policy') is null`)) && (await val(db, `select count(*) from pg_constraint where conrelid='wfo.wfo_employee_tax_profile'::regclass and contype='u'`)) == 1 &&
  (await val(db, `select is_nullable from information_schema.columns where table_name='wfo_employee_bank_account' and column_name='ifsc'`)) === 'NO' &&
  (await val(db, `select count(*) from supabase_migrations.schema_migrations where version='20261112110000'`)) == 0)
const pick = (rows, t) => rows.find((r) => r.table_name === t)
ok('after rollback the employee table is byte-identical to its pre-file state', JSON.stringify(pick(await q(db, SNAP), 'wfo_employee')) === JSON.stringify(pick(before, 'wfo_employee')))
e = await err(db, FILE); ok('apply again after rollback works', !e, e && e.message)

// preflight drift
e = await err(await fresh({ ledger41: false }), FILE); ok('preflight stops when file 41 is not applied', e && /file 41/.test(e.message), e && e.message)
const d2 = await fresh(); await d2.exec(`alter table wfo.wfo_employee_tax_profile drop constraint wfo_employee_tax_profile_employee_id_key`)
e = await err(d2, FILE); ok('preflight stops when the one-row unique constraint is already gone', e && /exactly one unique constraint/.test(e.message), e && e.message)
const d3 = await fresh(); await d3.exec(`alter table wfo.wfo_employee_bank_account alter column ifsc drop not null`)
e = await err(d3, FILE); ok('preflight stops when ifsc is already nullable', e && /ifsc is not NOT NULL/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

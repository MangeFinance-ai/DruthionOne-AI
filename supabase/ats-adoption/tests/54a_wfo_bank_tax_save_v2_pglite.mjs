/* global process, console, URL */
// Local PGlite test for 54a_wfo_bank_tax_save_v2_PROPOSED.sql and its rollback, on a STAND-IN of the wfo tables (not the live database).
// The two OLD function bodies are read from the rollback file, so the md5 guard is exercised against the real live text.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/54a_wfo_bank_tax_save_v2_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const F = fs.readFileSync(`${A}54a_wfo_bank_tax_save_v2_PROPOSED.sql`, 'utf8')
const R = fs.readFileSync(`${A}rollbacks/54a_wfo_bank_tax_save_v2_PROPOSED_rollback.sql`, 'utf8')
const VER = fs.readFileSync(`${A}54a_wfo_bank_tax_save_v2_VERIFY.sql`, 'utf8')
const SNAP = fs.readFileSync(`${A}54a_wfo_bank_tax_save_v2_SNAPSHOT.sql`, 'utf8')
const oldBodies = [...R.matchAll(/create or replace function wfo\.(\w+)\(p_employee_id uuid, p_payload jsonb\)[^$]*\$f\$([\s\S]*?)\$f\$;/g)].map((m) => ({ name: m[1], body: m[2] }))
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), SELF = u(901), E1 = u(1), E2 = u(2), E3 = u(3)
const call = async (db, who, org, fnName, emp, payload) => {
  await db.exec(`set test.uid='${who}'; set test.org='${org}'`)
  const e = await err(db, `select wfo.${fnName}('${emp}', '${JSON.stringify(payload).replace(/'/g, "''")}'::jsonb)`)
  return e
}
const tax = (db, p) => call(db, HR, 181, 'fn_wfo_save_employee_tax_profile', E1, p)
const bank = (db, p, emp = E1) => call(db, HR, 181, 'fn_wfo_save_employee_bank_account', emp, p)

async function fresh({ ledger54 = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${ledger54 ? `insert into supabase_migrations.schema_migrations values ('20261112230000', 'profile_functions');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.grants (iface text, priv text);
    insert into admin.grants values ('WFO_HR_EMP_TAX','CREATE'),('WFO_HR_EMP_TAX','UPDATE'),('WFO_HR_EMP_BANK','CREATE'),('WFO_HR_EMP_BANK','UPDATE');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$
      select current_setting('test.uid', true) = '${HR}' and exists (select 1 from admin.grants g where g.iface = any($2) and g.priv = $3) $$;
    create function mfin.fn_mfin_bank_encrypt(text) returns bytea language sql as $$ select convert_to('ENC:' || $1, 'utf8') $$;
    create function mfin.fn_mfin_bank_fingerprint(text) returns text language sql as $$ select md5($1) $$;
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, auth_user_id uuid);
    insert into wfo.wfo_employee values ('${E1}', 181, null), ('${E2}', 181, null), ('${E3}', 182, null), ('${SELF}', 181, '${SELF}');
    create table wfo.wfo_employee_tax_profile (tax_profile_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, pan_enc bytea, pan_last4 text, tax_regime text,
      status boolean not null default true, created_at timestamptz default now(), updated_at timestamptz, created_by_auth_user_id uuid, updated_by_auth_user_id uuid,
      country_code char(2) not null default 'IN', effective_from date not null default current_date, effective_to date,
      filing_status text check (filing_status in ('single','mfj','hoh')), w4_step2_multiple_jobs boolean, w4_dependents_amount numeric(14,2) check (w4_dependents_amount >= 0), w4_other_income numeric(14,2),
      w4_deductions numeric(14,2), w4_extra_withholding numeric(14,2), state_code text, state_election_percent numeric(18,8) check (state_election_percent between 0 and 100),
      pf_eligible boolean, esi_eligible boolean, pt_state_code text, nps_opt_in boolean,
      constraint period_chk check (effective_to is null or effective_to >= effective_from),
      constraint shape_chk check ((country_code = 'IN' and filing_status is null and state_code is null and state_election_percent is null and w4_extra_withholding is null)
        or (country_code = 'US' and pan_enc is null and pan_last4 is null and tax_regime is null and pf_eligible is null and pt_state_code is null)));
    create unique index ux_open on wfo.wfo_employee_tax_profile (employee_id) where status and effective_to is null;
    create table wfo.wfo_employee_bank_account (bank_account_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, account_holder_name text, bank_name text, branch text,
      ifsc text, account_number_enc bytea, account_last4 text, number_fingerprint text, status boolean not null default true, updated_at timestamptz, created_by_auth_user_id uuid, updated_by_auth_user_id uuid,
      country_code char(2) not null default 'IN', routing_number_enc bytea, routing_last4 text, account_type text,
      constraint shape_chk check ((country_code = 'IN' and ifsc is not null and routing_number_enc is null and routing_last4 is null and account_type is null)
        or (country_code = 'US' and ifsc is null and routing_number_enc is not null and routing_last4 is not null and account_type is not null)));
    grant usage on schema wfo to authenticated;
    revoke all on table wfo.wfo_employee_tax_profile, wfo.wfo_employee_bank_account from public, anon, authenticated;
    grant select (tax_profile_id, employee_id, pan_last4, tax_regime, status) on wfo.wfo_employee_tax_profile to authenticated;
    grant select (bank_account_id, employee_id, account_last4, country_code, routing_last4, account_type) on wfo.wfo_employee_bank_account to authenticated;
  `)
  for (const f of oldBodies) await db.exec(`create function wfo.${f.name}(p_employee_id uuid, p_payload jsonb) returns jsonb language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $f$${f.body}$f$; revoke all on function wfo.${f.name}(uuid, jsonb) from public; grant execute on function wfo.${f.name}(uuid, jsonb) to authenticated;`)
  return db
}

ok('both old bodies were read from the rollback file', oldBodies.length === 2)
let db = await fresh()
ok('the old bodies carry the md5s named in the file', (await val(db, `select count(*) from pg_proc where proname in ('fn_wfo_save_employee_tax_profile') and md5(prosrc) = 'd447b94d7718f0e76fe47cab22507a5f'`)) == 1 && (await val(db, `select count(*) from pg_proc where proname = 'fn_wfo_save_employee_bank_account' and md5(prosrc) = '24bcb27e3f5e5139dc50bfee1b841225'`)) == 1)
let e = await err(await fresh({ ledger54: false }), F); ok('preflight stops when file 54 is not applied', e && /C5A_DRIFT.*file 54/.test(e.message), e && e.message)
const dd = await fresh(); await dd.exec(`create or replace function wfo.fn_wfo_save_employee_bank_account(p_employee_id uuid, p_payload jsonb) returns jsonb language sql as $$ select '{}'::jsonb $$`)
e = await err(dd, F); ok('preflight stops on a drifted body', e && /C5A_DRIFT.*fn_wfo_save_employee_bank_account/.test(e.message), e && e.message)
e = await err(db, F); ok('file 54a applies', !e, e && e.message)
ok('new bodies have the md5s named in the file', (await val(db, `select count(*) from pg_proc where proname = 'fn_wfo_save_employee_tax_profile' and md5(prosrc) = '891a96e79a656cb581832f5d1b11437b'`)) == 1)
ok('ledger row written', (await val(db, `select count(*) from supabase_migrations.schema_migrations where version = '20261112232000'`)) == 1)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))

const today = await val(db, `select current_date::text`)
const plus = async (n) => val(db, `select (current_date + ${n})::text`)
// India
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'new' }); ok('India first save works (as before)', !e, e && e.message)
ok('one open row, PAN last four, effective today, PAN encrypted', (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and pan_last4 = '234F' and effective_from = current_date and pan_enc is not null`)) == 1)
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'old' }); ok('same date again corrects the row in place (still 1 row)', !e && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}'`)) == 1 && (await val(db, `select tax_regime from wfo.wfo_employee_tax_profile where employee_id = '${E1}'`)) === 'old', e && e.message)
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'new', pf_eligible: true, effective_from: await plus(30) })
ok('a later date closes the old row the day before and adds a new one', !e && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}'`)) == 2 && (await val(db, `select effective_to::text from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and tax_regime = 'old'`)) === await plus(29), e && e.message)
ok('the old row\'s history is untouched (regime old kept) and the new row carries pf_eligible', (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and tax_regime = 'new' and pf_eligible and effective_to is null`)) == 1)
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'new', effective_from: today }); ok('an earlier start date is refused with the open row\'s date', e && /before the current profile starts on/.test(e.message), e && e.message)
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'old', effective_from: await plus(30) }); ok('correcting the open row keeps pf_eligible when the payload omits it', !e && (await val(db, `select pf_eligible::text from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and effective_to is null`)) === 'true', e && e.message)
e = await tax(db, { pan: 'BAD', tax_regime: 'new' }); ok('bad PAN refused with the old message', e && /valid PAN/.test(e.message))
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'x' }); ok('bad regime refused', e && /old or the new/.test(e.message))
e = await tax(db, { pan: 'ABCDE1234F', tax_regime: 'new', effective_from: 'tomorrow-ish' }); ok('bad date refused', e && /valid date/.test(e.message))
// US
const d60 = await plus(60)
e = await tax(db, { country_code: 'US', filing_status: 'hoh', w4_step2_multiple_jobs: true, w4_dependents_amount: 2000, w4_other_income: 100, w4_deductions: 300, w4_extra_withholding: 25.5, state_code: 'AZ', state_election_percent: 2.5, effective_from: d60 })
ok('a US save on a later date closes the India row and adds the US row', !e && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}'`)) == 3 && (await val(db, `select effective_to::text from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and country_code = 'IN' and effective_from = '${await plus(30)}'`)) === await plus(59), e && e.message)
ok('US row: Head of Household, multiple jobs, dependents, other adjustments, extra withholding, Arizona election 2.5 and no PAN', (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and country_code = 'US' and filing_status = 'hoh' and w4_step2_multiple_jobs and w4_dependents_amount = 2000 and w4_other_income = 100 and w4_deductions = 300 and w4_extra_withholding = 25.5 and state_code = 'AZ' and state_election_percent = 2.5 and pan_enc is null`)) == 1)
e = await tax(db, { country_code: 'US', filing_status: 'single', state_code: 'CA', effective_from: d60 }); ok('another state needs no change: CA stored, election blank', !e && (await val(db, `select state_code from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and country_code = 'US'`)) === 'CA' && (await val(db, `select state_election_percent from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and country_code = 'US'`)) === null, e && e.message)
e = await tax(db, { country_code: 'US', filing_status: 'widowed', effective_from: d60 }); ok('bad filing status refused', e && /filing status/.test(e.message))
e = await tax(db, { country_code: 'US', filing_status: 'single', state_election_percent: 5, effective_from: d60 }); ok('an election without a state is refused', e && /Choose the state/.test(e.message))
e = await tax(db, { country_code: 'US', filing_status: 'single', state_code: 'AZ', state_election_percent: 101, effective_from: d60 }); ok('an election over 100 is refused', e && /between 0 and 100/.test(e.message))
e = await tax(db, { country_code: 'US', filing_status: 'single', w4_extra_withholding: -1, effective_from: d60 }); ok('a negative amount is refused', e && /cannot be negative/.test(e.message))
e = await tax(db, { country_code: 'US', filing_status: 'single', w4_dependents_amount: 'abc', effective_from: d60 }); ok('a non-number amount is refused', e && /must be numbers/.test(e.message))
e = await tax(db, { country_code: 'IN', pan: 'ABCDE1234F', tax_regime: 'new', effective_from: d60 }); ok('changing country on the same start date is refused', e && /change the country/.test(e.message), e && e.message)
e = await tax(db, { country_code: 'GB', effective_from: d60 }); ok('an unsupported country is refused', e && /India \(IN\) and the United States/.test(e.message))
e = await tax(db, { country_code: 'US', filing_status: 'mfj', effective_from: await plus(90) })
ok('a US row can be followed by another US row (history grows, one open)', !e && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}'`)) == 4 && (await val(db, `select count(*) from wfo.wfo_employee_tax_profile where employee_id = '${E1}' and effective_to is null`)) == 1, e && e.message)
// access
e = await call(db, SELF, 181, 'fn_wfo_save_employee_tax_profile', SELF, { pan: 'ABCDE1234F', tax_regime: 'new' }); ok('own record refused', e && /cannot change your own pay details/.test(e.message))
e = await call(db, HR, 181, 'fn_wfo_save_employee_tax_profile', E3, { pan: 'ABCDE1234F', tax_regime: 'new' }); ok('another organization refused (42501)', e && e.code === '42501')
e = await call(db, u(777), 181, 'fn_wfo_save_employee_tax_profile', E2, { pan: 'ABCDE1234F', tax_regime: 'new' }); ok('no privilege refused with the interface name', e && /permission on Tax profile/.test(e.message))
// bank
e = await bank(db, { account_holder_name: 'A B', bank_name: 'HDFC', ifsc: 'HDFC0001234', account_number: '123456789', confirm_account_number: '123456789' }); ok('India bank save works (as before)', !e, e && e.message)
e = await bank(db, { account_holder_name: 'A B', bank_name: 'HDFC', ifsc: 'bad', account_number: '123456789', confirm_account_number: '123456789' }); ok('India: bad IFSC refused', e && /IFSC/.test(e.message))
e = await bank(db, { country_code: 'US', account_holder_name: 'A B', bank_name: 'Chase', routing_number: '021000021', account_type: 'checking', account_number: '000123456789', confirm_account_number: '000123456789' })
ok('US bank save works; IFSC cleared; routing encrypted; last fours; still one active row', !e && (await val(db, `select count(*) from wfo.wfo_employee_bank_account where employee_id = '${E1}' and status and country_code = 'US' and ifsc is null and routing_last4 = '0021' and account_last4 = '6789' and account_type = 'checking' and routing_number_enc is not null`)) == 1 && (await val(db, `select count(*) from wfo.wfo_employee_bank_account where employee_id = '${E1}'`)) == 1, e && e.message)
e = await bank(db, { country_code: 'US', account_holder_name: 'A B', bank_name: 'Chase', routing_number: '021000022', account_type: 'checking', account_number: '12345678', confirm_account_number: '12345678' }); ok('US: a routing number that fails the checksum is refused', e && /not valid/.test(e.message))
e = await bank(db, { country_code: 'US', account_holder_name: 'A B', bank_name: 'Chase', routing_number: '12345', account_type: 'checking', account_number: '12345678', confirm_account_number: '12345678' }); ok('US: a short routing number is refused', e && /9 digits/.test(e.message))
e = await bank(db, { country_code: 'US', account_holder_name: 'A B', bank_name: 'Chase', routing_number: '021000021', account_type: 'brokerage', account_number: '12345678', confirm_account_number: '12345678' }); ok('US: account type must be checking or savings', e && /checking or savings/.test(e.message))
e = await bank(db, { country_code: 'US', account_holder_name: 'A B', bank_name: 'Chase', routing_number: '021000021', account_type: 'savings', account_number: '12345678', confirm_account_number: '12345679' }); ok('US: mismatched confirmation refused', e && /do not match/.test(e.message))
e = await bank(db, { country_code: 'US', account_holder_name: 'C D', bank_name: 'Chase', routing_number: '021000021', account_type: 'savings', account_number: '000123456789', confirm_account_number: '000123456789' }, E2)
ok('a second person with the same account number gets the duplicate warning', !e && (await val(db, `select count(*) from wfo.wfo_employee_bank_account`)) == 2, e && e.message)
await db.exec(`set test.uid='${HR}'; set test.org='181'`)
const w = await val(db, `select (wfo.fn_wfo_save_employee_bank_account('${E1}', '{"account_holder_name":"A B","bank_name":"HDFC","ifsc":"HDFC0001234","account_number":"000123456789","confirm_account_number":"000123456789"}'::jsonb) ->> 'duplicate_account_warning')`)
ok('switching back to India clears the US fields and flags the duplicate', w === 'true' && (await val(db, `select count(*) from wfo.wfo_employee_bank_account where employee_id = '${E1}' and country_code = 'IN' and routing_number_enc is null and routing_last4 is null and account_type is null`)) == 1, w)
await db.exec(`set role authenticated; set test.uid='${u(5)}'`)
let r = await err(db, `select routing_number_enc from wfo.wfo_employee_bank_account`); ok('the encrypted routing number is unreadable to users', r && /permission denied/.test(r.message))
r = await err(db, `select filing_status, state_code from wfo.wfo_employee_tax_profile`); ok('the new tax columns are readable once granted (row access is RLS\'s job)', !r, r && r.message)
await db.exec('reset role')
e = await call(db, SELF, 181, 'fn_wfo_save_employee_bank_account', SELF, {}); ok('bank: own record refused', e && /cannot change your own/.test(e.message))
// SNAPSHOT / VERIFY run
let verr = null
for (const stmt of [...SNAP.split(/;\s*\n/), ...VER.split(/;\s*\n/)].map((s) => s.trim()).filter((s) => /^select/im.test(s))) { try { await db.query(stmt.replace(/^(--.*\n)+/, '')) } catch (x) { verr = x; console.log('SQL ERR', x.message) } }
ok('every SNAPSHOT and VERIFY statement runs', !verr)
// rollback
e = await err(db, R); ok('rollback refuses while history or US rows exist', e && /C5A_ROLLBACK_DATA/.test(e.message), e && e.message)
const d2 = await fresh(); await err(d2, F)
await call(d2, HR, 181, 'fn_wfo_save_employee_tax_profile', E1, { pan: 'ABCDE1234F', tax_regime: 'new' })
e = await err(d2, R); ok('rollback runs on a clean database and restores the old bodies', !e && (await val(d2, `select count(*) from pg_proc where proname = 'fn_wfo_save_employee_tax_profile' and md5(prosrc) = 'd447b94d7718f0e76fe47cab22507a5f'`)) == 1 && (await val(d2, `select count(*) from pg_proc where proname = 'fn_wfo_save_employee_bank_account' and md5(prosrc) = '24bcb27e3f5e5139dc50bfee1b841225'`)) == 1, e && e.message)
ok('and removes the ledger row', (await val(d2, `select count(*) from supabase_migrations.schema_migrations where version = '20261112232000'`)) == 0)
e = await err(d2, F); ok('apply after rollback works', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

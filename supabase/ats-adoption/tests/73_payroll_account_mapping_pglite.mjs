/* global process, console, URL */
// Local PGlite test for 73_payroll_account_mapping_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/73_payroll_account_mapping_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('73_payroll_account_mapping_PROPOSED.sql'), R = rd('rollbacks/73_payroll_account_mapping_PROPOSED_rollback.sql'), V = rd('73_payroll_account_mapping_VERIFY.sql'), S = rd('73_payroll_account_mapping_SNAPSHOT.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 400)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select (${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const ADM = u(900), VIEW = u(901), NOPE = u(902)
const LE = u(50), LE2 = u(51), LE_OTHERORG = u(52), LE_OFF = u(53)
const as = (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)
const acct = (n) => u(1000 + n)

async function fresh({ dropCol = null } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    insert into supabase_migrations.schema_migrations values ('20261118022744', 'latest_live');
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.organization (organization_id bigint primary key); insert into admin.organization values (181), (182);
    create table admin.application_interface (interface_id bigint generated always as identity primary key, interface_code text, route text); insert into admin.application_interface (interface_code, route) values ('MFIN_PAYROLL_SETUP', '/mfin/payroll/setup');
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${ADM}','MFIN_PAYROLL_SETUP','READ'), ('${ADM}','MFIN_PAYROLL_SETUP','UPDATE'), ('${VIEW}','MFIN_PAYROLL_SETUP','READ');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create function mfin.fn_mfin_read_org(p text) returns bigint language plpgsql as $$ begin if not admin.fn_has_interface_privilege_in_org(0, array[p], 'READ') then raise exception 'You do not have permission to view this in the current organization.' using errcode = '42501'; end if; return admin.fn_caller_organization_id(); end $$;
    create function mfin.fn_mfin_write_org(p text, pr text) returns bigint language plpgsql as $$ begin if not admin.fn_has_interface_privilege_in_org(0, array[p], pr) then raise exception 'You do not have permission to do this in the current organization.' using errcode = '42501'; end if; return admin.fn_caller_organization_id(); end $$;
    create function mfin.fn_mfin_assert_payload_keys(p_payload jsonb, p_allowed text[], p_what text) returns void language plpgsql immutable as $$
      declare v_bad text; begin
        if p_payload is null or jsonb_typeof(p_payload) <> 'object' then raise exception '% must be a JSON object.', p_what; end if;
        select string_agg(k, ', ' order by k) into v_bad from jsonb_object_keys(p_payload) as k where k <> all(p_allowed);
        if v_bad is not null then raise exception '% contains field(s) this contract does not accept: %.', p_what, v_bad using errcode = 'invalid_parameter_value'; end if; end $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, legal_entity_code text, legal_name text, functional_currency_code char(3), status text);
    insert into mfin.legal_entity values ('${LE}', 181, 'DTS-IN', 'DTS India', 'INR', 'ACTIVE'), ('${LE2}', 181, 'DTS-US', 'DTS LLC', 'USD', 'ACTIVE'), ('${LE_OTHERORG}', 182, 'OTH', 'Other', 'INR', 'ACTIVE'), ('${LE_OFF}', 181, 'OLD', 'Closed', 'INR', 'INACTIVE');
    create table mfin.chart_of_accounts (id uuid primary key, organization_id bigint, legal_entity_id uuid);
    insert into mfin.chart_of_accounts values ('${u(700)}', 181, '${LE}'), ('${u(701)}', 181, '${LE2}');
    create table mfin.account (id uuid primary key, chart_of_accounts_id uuid, account_code text, account_name text, account_type_code text, status text default 'ACTIVE', allow_posting boolean default true, control_account boolean default false,
      customer_required boolean default false, vendor_required boolean default false, project_required boolean default false, resource_required boolean default false, tax_code_required boolean default false, department_required boolean default false);
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code) values
      ('${acct(1)}','${u(700)}','6000','Salaries and wages','EXPENSE'), ('${acct(2)}','${u(700)}','2200','Payroll Payable','LIABILITY'), ('${acct(3)}','${u(700)}','2300','PF Liability','LIABILITY'),
      ('${acct(4)}','${u(700)}','1500','Advances','ASSET'), ('${acct(5)}','${u(701)}','6000','Salaries and wages US','EXPENSE');
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code, project_required, resource_required) values ('${acct(6)}','${u(700)}','5010','Billable Employee Labor','COST_OF_REVENUE', true, true);
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code, control_account) values ('${acct(7)}','${u(700)}','2000','Accounts Payable','LIABILITY', true);
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code, customer_required) values ('${acct(8)}','${u(700)}','1200','Receivables','ASSET', true);
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code, status) values ('${acct(9)}','${u(700)}','2999','Closed Liab','LIABILITY','INACTIVE');
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code, allow_posting) values ('${acct(10)}','${u(700)}','2000H','Header','LIABILITY', false);
    insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code, tax_code_required, department_required) values ('${acct(11)}','${u(700)}','2140','Withholding Tax Payable','LIABILITY', true, false), ('${acct(12)}','${u(700)}','6001','Dept Salaries','EXPENSE', false, true);
    create table mfin.accounting_book (id uuid primary key default gen_random_uuid(), legal_entity_id uuid, book_type text, status text);
    create table mfin.bank_account (id uuid primary key default gen_random_uuid(), legal_entity_id uuid, gl_account_id uuid);
    create table wfo.wfo_payroll_authority (authority_id uuid primary key default gen_random_uuid(), organization_id bigint, statutory_codes text[], status boolean default true, legal_entity_uuid uuid);
    create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint, statutory_code text, is_active boolean default true);
    insert into wfo.wfo_payroll_component_config (organization_id, statutory_code) values (181, 'EPF'), (0, 'TDS_192'), (181, null);
    insert into wfo.wfo_payroll_authority (organization_id, statutory_codes) values (181, array['PT']);
    create table admin.grant_gap_fix_log (id serial primary key, note text);
    grant usage on schema mfin, wfo, admin to authenticated, anon;
  `)
  if (dropCol) await db.exec(dropCol)
  return db
}

let db = await fresh({ dropCol: 'alter table mfin.account drop column resource_required' })
let e = await err(db, F)
ok('preflight names a missing column and changes nothing', e && /mfin\.account\.resource_required/.test(e.message) && (await val(db, `select to_regclass('mfin.payroll_account_map') is null`)) === true, e && e.message)
db = await fresh()
await db.exec(`insert into supabase_migrations.schema_migrations values ('20261120000000', 'newer')`)
e = await err(db, F); ok('preflight refuses when a newer ledger row exists', e && /newer than 20261119073000/.test(e.message), e && e.message)
db = await fresh()
e = await err(db, F); ok('file 73 applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
ok('seven roles, two required', (await val(db, `select count(*) from mfin.payroll_account_role`)) == 7 && (await val(db, `select string_agg(role_code, ',' order by role_code) from mfin.payroll_account_role where is_required`)) === 'PAYROLL_PAYABLE,SALARY_EXPENSE')
ok('no account ids or rates seeded', (await val(db, `select count(*) from mfin.payroll_account_map`)) == 0)

await as(db, ADM)
const save = (p, le = LE) => js(db, `mfin.fn_mfin_payroll_account_map_save('${le}', '${JSON.stringify(p)}'::jsonb)`)
let r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(1) }); ok('maps SALARY_EXPENSE to an expense account', !r.e && r.v.unchanged === false, r.e && r.e.message)
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(1) }); ok('saving the same mapping again changes nothing (idempotent)', !r.e && r.v.unchanged === true)
r = await save({ role_code: 'PAYROLL_PAYABLE', account_id: acct(2) }); ok('maps PAYROLL_PAYABLE', !r.e)
r = await save({ role_code: 'STATUTORY_LIABILITY', statutory_code: 'epf', account_id: acct(3) }); ok('maps a statutory code (lower case is stored upper)', !r.e && (await val(db, `select statutory_code from mfin.payroll_account_map where role_code = 'STATUTORY_LIABILITY'`)) === 'EPF', r.e && r.e.message)
r = await save({ role_code: 'EMPLOYEE_RECOVERY_RECEIVABLE', deduction_type: 'advance', account_id: acct(4) }); ok('maps advances to an asset account', !r.e, r.e && r.e.message)

r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(11) }); ok('NEG: a liability account for an expense role is refused naming the types', r.e && r.e.code === '23514' && /needs one of: EXPENSE, COST_OF_REVENUE/.test(r.e.message), r.e && r.e.message)
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(6) }); ok('NEG: 5010 (project and resource required) is refused', r.e && /requires a project and a resource/.test(r.e.message), r.e && r.e.message)
r = await save({ role_code: 'PAYROLL_PAYABLE', account_id: acct(7) }); ok('NEG: a control account is refused', r.e && /control account/.test(r.e.message), r.e && r.e.message)
r = await save({ role_code: 'EMPLOYEE_RECOVERY_RECEIVABLE', deduction_type: 'loan', account_id: acct(8) }); ok('NEG: an account that needs a customer is refused', r.e && /customer or a vendor/.test(r.e.message), r.e && r.e.message)
r = await save({ role_code: 'PAYROLL_OTHER_PAYABLE', deduction_type: 'other', account_id: acct(9) }); ok('NEG: a closed account is refused', r.e && /closed or does not accept/.test(r.e.message))
r = await save({ role_code: 'PAYROLL_OTHER_PAYABLE', deduction_type: 'other', account_id: acct(10) }); ok('NEG: a header (no posting) account is refused', r.e && /closed or does not accept/.test(r.e.message))
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(5) }); ok('NEG: an account from another entity\'s chart is refused', r.e && /not in this legal entity/.test(r.e.message), r.e && r.e.message)
r = await save({ role_code: 'STATUTORY_LIABILITY', account_id: acct(3) }); ok('NEG: a keyed role without its key is refused', r.e && /needs a statutory code/.test(r.e.message), r.e && r.e.message)
r = await save({ role_code: 'STATUTORY_LIABILITY', statutory_code: 'PT', deduction_type: 'pt', account_id: acct(3) }); ok('NEG: a statutory role with a deduction type is refused', r.e && /needs a statutory code and no deduction type/.test(r.e.message))
r = await save({ role_code: 'SALARY_EXPENSE', statutory_code: 'X1', account_id: acct(1) }); ok('NEG: an unkeyed role with a key is refused', r.e && /takes neither/.test(r.e.message))
r = await save({ role_code: 'EMPLOYEE_RECOVERY_RECEIVABLE', deduction_type: 'pt', account_id: acct(4) }); ok('NEG: recovery receivable only for advance and loan', r.e && /only for deduction types advance and loan/.test(r.e.message))
r = await save({ role_code: 'NOPE', account_id: acct(1) }); ok('NEG: unknown role', r.e && r.e.code === 'P0002')
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(1), gl: 'x' }); ok('NEG: an unknown payload key is refused, not ignored', r.e && /does not accept: gl/.test(r.e.message) && r.e.code === '22023', r.e && r.e.message)
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(1) }, LE_OTHERORG); ok('NEG: an entity of another organization (42501)', r.e && r.e.code === '42501')
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(1) }, LE_OFF); ok('NEG: an inactive entity (23514)', r.e && r.e.code === '23514')
ok('a refused save wrote nothing', (await val(db, `select count(*) from mfin.payroll_account_map`)) == 4)

// replace keeps history
await db.exec(`update mfin.account set account_name = 'x' where false`)
await db.exec(`insert into mfin.account (id, chart_of_accounts_id, account_code, account_name, account_type_code) values ('${acct(20)}','${u(700)}','6100','Salaries 2','EXPENSE')`)
r = await save({ role_code: 'SALARY_EXPENSE', account_id: acct(20), note: 'moved' }); ok('changing the account replaces it', !r.e && r.v.unchanged === false && !!r.v.replaced_id, r.e && r.e.message)
ok('history kept: one ACTIVE, one INACTIVE for that role; only the new account is active', (await val(db, `select count(*) filter (where status='ACTIVE') || '/' || count(*) filter (where status='INACTIVE') from mfin.payroll_account_map where role_code = 'SALARY_EXPENSE'`)) === '1/1'
   && (await val(db, `select account_id from mfin.payroll_account_map where role_code = 'SALARY_EXPENSE' and status = 'ACTIVE'`)) === acct(20))
// direct tamper as superuser still hits the trigger
e = await err(db, `delete from mfin.payroll_account_map`); ok('NEG: a mapping is never deleted', e && /never deleted/.test(e.message), e && e.message)
e = await err(db, `update mfin.payroll_account_map set account_id = '${acct(1)}' where status = 'ACTIVE' and role_code = 'SALARY_EXPENSE'`); ok('NEG: an active mapping cannot be edited in place', e && /cannot be edited/.test(e.message), e && e.message)
e = await err(db, `update mfin.payroll_account_map set status = 'ACTIVE' where status = 'INACTIVE'`); ok('NEG: an inactive mapping cannot be reactivated', e && /cannot be reactivated/.test(e.message), e && e.message)
e = await err(db, `insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, account_id, created_by, updated_by) values (182, '${LE}', 'SALARY_EXPENSE', '${acct(1)}', '${ADM}', '${ADM}')`); ok('NEG: a row whose organization is not the entity\'s is refused', e && /does not belong to this organization/.test(e.message), e && e.message)
e = await err(db, `insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, account_id, created_by, updated_by) values (181, '${LE}', 'SALARY_EXPENSE', '${acct(1)}', '${ADM}', '${ADM}')`); ok('NEG: a second ACTIVE row for the same key is refused by the unique index', e && /payroll_account_map_active_uq|duplicate/.test(e.message), e && e.message)

// list
r = await js(db, `mfin.fn_mfin_payroll_account_map_list('${LE}')`)
const cand = r.v?.candidate_accounts?.map((x) => x.account_code) ?? []
ok('list returns 7 roles with the active mappings', !r.e && r.v.roles.length === 7 && r.v.roles.find((x) => x.role_code === 'SALARY_EXPENSE').mappings.length === 1 && r.v.roles.find((x) => x.role_code === 'SALARY_EXPENSE').mappings[0].account_code === '6100', r.e && r.e.message)
ok('candidates exclude control, project-required, customer-required, closed, header and other-entity accounts', !['5010','2000','1200','2999','2000H'].some((c) => cand.includes(c)) && cand.includes('6000') && cand.includes('2200') && !cand.includes('6000-US'), cand.join())
ok('candidates carry warnings for tax-code and department flags', r.v.candidate_accounts.find((x) => x.account_code === '2140').warnings.length === 1 && r.v.candidate_accounts.find((x) => x.account_code === '6001').warnings.length === 1)
await as(db, VIEW); r = await js(db, `mfin.fn_mfin_payroll_account_map_list('${LE}')`); ok('READ alone can list', !r.e)
r = await js(db, `mfin.fn_mfin_payroll_account_map_save('${LE}', '{"role_code":"SALARY_EXPENSE","account_id":"${acct(1)}"}'::jsonb)`); ok('READ alone cannot save (42501)', r.e && r.e.code === '42501')
await as(db, NOPE); r = await js(db, `mfin.fn_mfin_payroll_account_map_list('${LE}')`); ok('no privilege cannot list', r.e && r.e.code === '42501')
await as(db, ADM, 182); r = await js(db, `mfin.fn_mfin_payroll_account_map_list('${LE}')`); ok('an entity of another active organization is refused', r.e && r.e.code === '42501', r.e && r.e.message)
await as(db, ADM)

// readiness
r = await js(db, `mfin.fn_mfin_payroll_account_map_readiness('${LE}')`)
const miss = r.v?.missing ?? []
ok('readiness: not ready; PT (authority) is missing a liability; EPF is mapped; template TDS_192 is missing; no book; no bank', !r.e && r.v.ready === false && miss.some((m) => /PT\./.test(m)) && !miss.some((m) => /EPF/.test(m)) && miss.some((m) => /TDS_192/.test(m)) && miss.some((m) => /PRIMARY accounting book/.test(m)) && miss.some((m) => /bank account linked/.test(m)), JSON.stringify(r.v ?? r.e?.message))
ok('readiness: required roles are mapped so none is listed', !miss.some((m) => /Salaries and wages|Payroll payable/.test(m)))
await db.exec(`insert into mfin.accounting_book (legal_entity_id, book_type, status) values ('${LE}', 'SECONDARY', 'ACTIVE')`)
r = await js(db, `mfin.fn_mfin_payroll_account_map_readiness('${LE}')`); ok('a SECONDARY book alone does not satisfy the PRIMARY test', r.v.missing.some((m) => /PRIMARY accounting book/.test(m)))
await db.exec(`insert into mfin.accounting_book (legal_entity_id, book_type, status) values ('${LE}', 'PRIMARY', 'ACTIVE'); insert into mfin.bank_account (legal_entity_id, gl_account_id) values ('${LE}', '${acct(2)}')`)
await save({ role_code: 'STATUTORY_LIABILITY', statutory_code: 'PT', account_id: acct(11) })
await save({ role_code: 'STATUTORY_LIABILITY', statutory_code: 'TDS_192', account_id: acct(11) })
r = await js(db, `mfin.fn_mfin_payroll_account_map_readiness('${LE}')`); ok('readiness: ready once every code, the book and the bank are in place', r.v.ready === true && r.v.missing.length === 0, JSON.stringify(r.v))
ok('readiness warns about the mapped 2140 (tax code required)', r.v.warnings.length === 2 && r.v.warnings.every((w) => /2140/.test(w) && /tax code/.test(w)), JSON.stringify(r.v.warnings))
r = await js(db, `mfin.fn_mfin_payroll_account_map_readiness('${LE2}')`); ok('readiness is per entity (the US entity has nothing mapped)', r.v.ready === false && r.v.missing.length > 3)

// privileges and RLS
await db.exec(`set role anon`); e = await err(db, `select mfin.fn_mfin_payroll_account_map_list('${LE}')`); ok('anon cannot call the list', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated`); e = await err(db, `select * from mfin.payroll_account_map`); ok('authenticated cannot read the table directly (no grant)', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated`); e = await err(db, `insert into mfin.payroll_account_map (organization_id, legal_entity_id, role_code, account_id, created_by, updated_by) values (181, '${LE}', 'PAYROLL_PAYABLE', '${acct(2)}', '${ADM}', '${ADM}')`); ok('authenticated cannot write the table directly', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`set role authenticated`); e = await err(db, `select mfin.fn_mfin_payroll_account_refusal('${acct(1)}', '${LE}', null)`); ok('authenticated cannot call the internal refusal helper', e && /permission denied/.test(e.message)); await db.exec('reset role')
ok('RLS on both tables with restrictive policies', (await val(db, `select count(*) from pg_class where relnamespace = 'mfin'::regnamespace and relname in ('payroll_account_role','payroll_account_map') and relrowsecurity`)) == 2 && (await val(db, `select count(*) from pg_policies where schemaname='mfin' and tablename like 'payroll_account%' and permissive='RESTRICTIVE'`)) == 3)

// SNAPSHOT + VERIFY statements run on the applied database (SNAPSHOT item 1 runs after apply here, only to prove the SQL parses)
let verr = null, ran = 0
for (const stmt of [...S.split(/;\s*\n/), ...V.split(/;\s*\n/)].map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^(select|with)/i.test(s))) { try { await db.query(stmt); ran++ } catch (x) { verr = x; console.log('SQL ERR', x.message, '\n', stmt.slice(0, 120)) } }
ok('every SNAPSHOT and VERIFY statement runs (' + ran + ')', !verr && ran >= 14)
ok('VERIFY item 1 reads 2/5/1/7', JSON.stringify((await q(db, `select (select count(*) from pg_class where relnamespace = 'mfin'::regnamespace and relname in ('payroll_account_role', 'payroll_account_map')) as tables, (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_account_refusal','fn_mfin_payroll_account_map_guard','fn_mfin_payroll_account_map_list','fn_mfin_payroll_account_map_save','fn_mfin_payroll_account_map_readiness')) as functions, (select count(*) from pg_trigger where tgrelid = 'mfin.payroll_account_map'::regclass and tgname = 'trg_mfin_payroll_account_map_guard' and not tgisinternal) as triggers, (select count(*) from mfin.payroll_account_role) as roles`))[0]).replace(/"/g, '') === '{tables:2,functions:5,triggers:1,roles:7}')

// rollback
e = await err(db, R); ok('rollback REFUSES while mappings exist', e && /ROLLBACK_REFUSED.*row/.test(e.message), e && e.message)
await db.exec(`alter table mfin.payroll_account_map disable trigger trg_mfin_payroll_account_map_guard; delete from mfin.payroll_account_map`)
e = await err(db, R); ok('rollback runs once the owner has cleared the mappings', !e, e && e.message)
ok('rollback removed the tables, functions and ledger row', (await val(db, `select to_regclass('mfin.payroll_account_map') is null and to_regclass('mfin.payroll_account_role') is null and not exists (select 1 from pg_proc where pronamespace = 'mfin'::regnamespace and proname like 'fn\\_mfin\\_payroll\\_account%') and not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119073000')`)) === true)
e = await err(db, F); ok('applies again after rollback', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

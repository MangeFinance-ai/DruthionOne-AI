/* global process, console, URL */
// Local PGlite test for 63_employee_legal_entity_PROPOSED.sql, its rollback, SNAPSHOT and VERIFY, on a STAND-IN (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/63_employee_legal_entity_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F = rd('63_employee_legal_entity_PROPOSED.sql'), R = rd('rollbacks/63_employee_legal_entity_PROPOSED_rollback.sql'), V = rd('63_employee_legal_entity_VERIFY.sql'), S = rd('63_employee_legal_entity_SNAPSHOT.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const js = async (db, s) => { try { return { v: JSON.parse(await val(db, `select (${s})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const HR = u(900), SELF = u(901), E1 = u(1), E2 = u(2), E3 = u(3), LE_INR = u(50), LE_USD = u(51), LE_OTHER = u(52), LE_OFF = u(53)
const as = (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)
async function fresh({ f41 = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${f41 ? `insert into supabase_migrations.schema_migrations values ('20261112100000', 'currency_legal_entity_foundation');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.grants (uid uuid, iface text, priv text); insert into admin.grants values ('${HR}','WFO_HR_EMPLOYEE','READ'),('${HR}','WFO_HR_EMPLOYEE','UPDATE'),('${SELF}','WFO_HR_EMPLOYEE','READ'),('${SELF}','WFO_HR_EMPLOYEE','UPDATE');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create table mfin.legal_entity (id uuid primary key, organization_id bigint, legal_entity_code text, legal_name text, functional_currency_code char(3), status text);
    insert into mfin.legal_entity values ('${LE_INR}', 181, 'DTS-IN', 'DTS India Pvt Ltd', 'INR', 'ACTIVE'), ('${LE_USD}', 181, 'DTS-US', 'DTS LLC', 'USD', 'ACTIVE'), ('${LE_OTHER}', 182, 'OTH', 'Other Org', 'INR', 'ACTIVE'), ('${LE_OFF}', 181, 'OLD', 'Closed Ltd', 'INR', 'INACTIVE');
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, auth_user_id uuid, first_name text, employment_status text default 'active', legal_entity_uuid uuid, updated_at timestamptz);
    insert into wfo.wfo_employee values ('${E1}', 181, null, 'Asha', null, null), ('${E2}', 181, null, 'Ravi', null, null), ('${E3}', 182, null, 'Zed', null, null), ('${SELF}', 181, '${SELF}', 'Hari', null, null);
    create function wfo.fn_assert() returns trigger language plpgsql as $f$ begin if new.legal_entity_uuid is not null and not exists (select 1 from mfin.legal_entity le where le.id = new.legal_entity_uuid and le.organization_id = new.organization_id) then raise exception 'That legal entity belongs to another organization.' using errcode = '23514'; end if; return new; end $f$;
    create trigger trg before insert or update of legal_entity_uuid on wfo.wfo_employee for each row execute function wfo.fn_assert();
    create table wfo.wfo_employee_compensation (employee_compensation_id uuid primary key default gen_random_uuid(), employee_id uuid, currency_code char(3), status boolean default true, effective_from date, effective_to date);
    insert into wfo.wfo_employee_compensation (employee_id, currency_code, effective_from) values ('${E2}', 'USD', '2026-01-01');
    grant usage on schema wfo to authenticated, anon;
  `)
  return db
}
let db = await fresh()
let e = await err(await fresh({ f41: false }), F); ok('preflight stops when file 41 is not applied', e && /file 41/.test(e.message), e && e.message)
e = await err(db, F); ok('file 63 applies', !e, e && e.message)
e = await err(db, F); ok('applying twice is refused', e && /already applied/.test(e.message))
await as(db, HR)
let r = await js(db, `wfo.fn_org_legal_entities(181)`); ok('the list holds the organization\'s ACTIVE entities only (not the other organization\'s, not the inactive one)', !r.e && r.v.rows.map((x) => x.code).join() === 'DTS-IN,DTS-US' && r.v.rows[0].currency_code === 'INR', r.e && r.e.message)
r = await js(db, `wfo.fn_set_employee_legal_entity('${E1}', '${LE_INR}')`); ok('HR assigns an entity to a person with no pay: returns the entity', !r.e && r.v.legal_entity.code === 'DTS-IN' && (await val(db, `select legal_entity_uuid from wfo.wfo_employee where employee_id = '${E1}'`)) === LE_INR, r.e && r.e.message)
r = await js(db, `wfo.fn_set_employee_legal_entity('${E1}', '${LE_USD}')`); ok('an entity can be changed (no pay in the way)', !r.e && r.v.legal_entity.code === 'DTS-US')
r = await js(db, `wfo.fn_set_employee_legal_entity('${E1}', null)`); ok('NULL clears it ("Legal entity not set")', !r.e && r.v.legal_entity === null && (await val(db, `select legal_entity_uuid is null from wfo.wfo_employee where employee_id = '${E1}'`)) === true)
r = await js(db, `wfo.fn_set_employee_legal_entity('${E2}', '${LE_INR}')`); ok('THE CURRENCY GUARD: a person paid in USD cannot move to an INR entity; the sentence is file 43\'s', r.e && r.e.code === '23514' && r.e.message === "Ravi's pay is set in USD, but DTS-IN pays in INR. Change the pay currency or move Ravi to the right legal entity.", r.e && r.e.message)
ok('and nothing changed', (await val(db, `select legal_entity_uuid is null from wfo.wfo_employee where employee_id = '${E2}'`)) === true)
r = await js(db, `wfo.fn_set_employee_legal_entity('${E2}', '${LE_USD}')`); ok('the matching entity (USD) is accepted', !r.e && r.v.legal_entity.code === 'DTS-US')
await db.exec(`update wfo.wfo_employee_compensation set effective_to = '2026-06-30' where employee_id = '${E2}'; update wfo.wfo_employee set legal_entity_uuid = null where employee_id = '${E2}'`)
r = await js(db, `wfo.fn_set_employee_legal_entity('${E2}', '${LE_INR}')`); ok('pay that has ended no longer blocks', !r.e, r.e && r.e.message)
r = await js(db, `wfo.fn_set_employee_legal_entity('${E1}', '${LE_OTHER}')`); ok('an entity of another organization is refused', r.e && r.e.code === '23514' && /another organization/.test(r.e.message))
r = await js(db, `wfo.fn_set_employee_legal_entity('${E1}', '${LE_OFF}')`); ok('an inactive entity is refused', r.e && r.e.code === '23514' && /not active/.test(r.e.message))
r = await js(db, `wfo.fn_set_employee_legal_entity('${E3}', '${LE_INR}')`); ok('an employee of another organization is refused (42501)', r.e && r.e.code === '42501')
await as(db, SELF); r = await js(db, `wfo.fn_set_employee_legal_entity('${SELF}', '${LE_INR}')`); ok('your own record is refused', r.e && /your own legal entity/.test(r.e.message))
await as(db, u(777)); r = await js(db, `wfo.fn_set_employee_legal_entity('${E1}', '${LE_INR}')`); ok('no privilege: refused naming the privilege', r.e && /UPDATE permission on Employees/.test(r.e.message))
r = await js(db, `wfo.fn_org_legal_entities(181)`); ok('and the list needs READ', r.e && /READ permission/.test(r.e.message))
await as(db, HR, 182); r = await js(db, `wfo.fn_org_legal_entities(181)`); ok('another organization\'s list is refused', r.e && r.e.code === '42501')
await db.exec(`set role anon`); e = await err(db, `select wfo.fn_org_legal_entities(181)`); ok('anon cannot call', e && /permission denied/.test(e.message)); await db.exec('reset role')
let verr = null
for (const stmt of [...S.split(/;\s*\n/), ...V.split(/;\s*\n/)].map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^select/i.test(s))) { try { await db.query(stmt) } catch (x) { verr = x; console.log('SQL ERR', x.message) } }
ok('every SNAPSHOT and VERIFY statement runs', !verr)
e = await err(db, R); ok('rollback runs, drops both functions and leaves the assigned entities', !e && (await val(db, `select to_regprocedure('wfo.fn_set_employee_legal_entity(uuid,uuid)') is null`)) === true && (await val(db, `select legal_entity_uuid from wfo.wfo_employee where employee_id = '${E2}'`)) === LE_INR, e && e.message)
e = await err(db, F); ok('applies again after rollback', !e, e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

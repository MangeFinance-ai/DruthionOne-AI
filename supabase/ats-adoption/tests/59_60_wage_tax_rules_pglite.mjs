/* global process, console, URL */
// Local PGlite test for files 59 (states), 60 (wage-tax rules and the estimate function), 60g (grants REVIEW) and their rollbacks, on a STAND-IN (not the live database).
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/59_60_wage_tax_rules_pglite.mjs
import fs from 'node:fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = decodeURIComponent(new URL('../', import.meta.url).pathname)
const rd = (f) => fs.readFileSync(`${A}${f}`, 'utf8')
const F59 = rd('59_admin_state_us_india_PROPOSED.sql'), R59 = rd('rollbacks/59_admin_state_us_india_PROPOSED_rollback.sql'), V59 = rd('59_admin_state_us_india_VERIFY.sql'), S59 = rd('59_admin_state_us_india_SNAPSHOT.sql')
const F60 = rd('60_mfin_wage_tax_rules_PROPOSED.sql'), R60 = rd('rollbacks/60_mfin_wage_tax_rules_PROPOSED_rollback.sql'), V60 = rd('60_mfin_wage_tax_rules_VERIFY.sql'), S60 = rd('60_mfin_wage_tax_rules_SNAPSHOT.sql')
const G60 = rd('60g_mfin_wage_tax_grants_REVIEW.sql'), RG60 = rd('rollbacks/60g_mfin_wage_tax_grants_REVIEW_rollback.sql')
let pass = 0, fail = 0
const ok = (n, c, x = '') => { if (c) { pass++; console.log('PASS', n) } else { fail++; console.log('FAIL', n, String(x).slice(0, 300)) } }
const q = async (db, s) => (await db.query(s)).rows
const val = async (db, s) => Object.values((await q(db, s))[0] ?? { v: null })[0]
const err = async (db, s) => { try { await db.exec(s); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return e } }
const u = (n) => `00000000-0000-4000-8000-${String(n).padStart(12, '0')}`
const ADMIN = u(900), READER = u(901), HRU = u(902), NOBODY = u(903)
const E_AZ = u(1), E_TX = u(2), E_NOSTATE = u(3), E_KA = u(4), E_NOADDR = u(5), E_CA = u(6), E_OTHER = u(7)
const as = (db, who, org = 181) => db.exec(`set test.uid='${who}'; set test.org='${org}'`)
const rpc = async (db, who, sqlExpr, org = 181) => { await as(db, who, org); try { return { v: JSON.parse(await val(db, `select (${sqlExpr})::text`)) } } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return { e } } }
const est = (db, emp, gross, who = ADMIN, asOf = '2026-06-01') => rpc(db, who, `mfin.fn_state_tax_estimate('${emp}', ${gross}, '${asOf}')`)
const save = (db, id, p, who = ADMIN) => rpc(db, who, `mfin.fn_wage_tax_rule_save(181, ${id ? `'${id}'` : 'null'}, '${JSON.stringify(p).replace(/'/g, "''")}'::jsonb)`)
const approve = (db, id, who = ADMIN) => rpc(db, who, `mfin.fn_wage_tax_rule_approve(181, '${id}')`)
const list = (db, f = {}, who = ADMIN) => rpc(db, who, `mfin.fn_wage_tax_rules_list(181, '${JSON.stringify(f)}'::jsonb)`)
const ruleId = (db, cc, st) => val(db, `select rule_id from mfin.wage_tax_rule where country_code='${cc}' and state_code='${st}' and organization_id is null`)

async function fresh({ f59 = false, f54a = true } = {}) {
  const db = new PGlite()
  await db.exec(`
    create role anon; create role authenticated; create role service_role;
    create schema admin; create schema wfo; create schema mfin; create schema auth; create schema supabase_migrations;
    create table supabase_migrations.schema_migrations (version text primary key, name text);
    ${f54a ? `insert into supabase_migrations.schema_migrations values ('20261112232000', 'wfo_bank_tax_save_v2');` : ''}
    create function auth.uid() returns uuid language sql as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
    create function admin.fn_auth_user_is_active(uuid) returns boolean language sql as $$ select true $$;
    create function admin.fn_session_must_change_password() returns boolean language sql as $$ select false $$;
    create function admin.fn_caller_organization_id() returns bigint language sql as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
    create table admin.organization (organization_id bigint primary key); insert into admin.organization values (181), (182);
    create table admin.country (country_id bigint primary key, country_code varchar, country_name varchar, status boolean default true);
    insert into admin.country values (1, 'IN', 'India'), (2, 'US', 'United States');
    create table admin.state (state_id bigint not null, country_id bigint not null, state_code varchar not null, state_name varchar not null, status boolean not null default true);
    insert into admin.state values (1, 2, 'AZ', 'Arizona'), (2, 1, 'TG', 'Telangana');
    create table admin.grants (uid uuid, iface text, priv text);
    insert into admin.grants values ('${ADMIN}','MFIN_PAYROLL_STATUTORY','READ'),('${ADMIN}','MFIN_PAYROLL_STATUTORY','CREATE'),('${ADMIN}','MFIN_PAYROLL_STATUTORY','UPDATE'),('${ADMIN}','MFIN_PAYROLL_STATUTORY','APPROVE'),
      ('${READER}','MFIN_PAYROLL_STATUTORY','READ'),('${HRU}','WFO_HR_EMP_TAX','READ');
    create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$
      select exists (select 1 from admin.grants g where g.uid = auth.uid() and g.iface = any($2) and g.priv = $3) $$;
    create table admin.role (role_id bigint primary key, role_code text, status boolean default true);
    create table admin.application_interface (interface_id bigint primary key, interface_code text, status boolean default true);
    create table admin.privilege (privilege_id bigint primary key, privilege_code text, status boolean default true);
    create table admin.role_interface_privilege (role_id bigint, interface_id bigint, privilege_id bigint, effect text, status boolean);
    create function admin.fn_is_valid_role_interface(bigint, bigint) returns boolean language sql as $$ select current_setting('test.valid', true) is distinct from 'no' $$;
    create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint);
    insert into wfo.wfo_employee values ('${E_AZ}', 181), ('${E_TX}', 181), ('${E_NOSTATE}', 181), ('${E_KA}', 181), ('${E_NOADDR}', 181), ('${E_CA}', 181), ('${E_OTHER}', 182);
    create table wfo.wfo_employee_address (employee_address_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid, state_id bigint, is_primary boolean, status boolean default true, created_at timestamptz default now(), updated_at timestamptz);
    create table wfo.wfo_employee_tax_profile (tax_profile_id uuid primary key default gen_random_uuid(), employee_id uuid, status boolean default true, country_code char(2), state_code text, state_election_percent numeric, effective_from date, effective_to date);
  `)
  if (f59) { const e = await err(db, F59); if (e) throw e }
  return db
}
const addr = (db, emp, st, primary = true) => db.exec(`insert into wfo.wfo_employee_address (organization_id, employee_id, state_id, is_primary) select organization_id, '${emp}', (select state_id from admin.state s join admin.country c using (country_id) where c.country_code = '${st[0]}' and s.state_code = '${st[1]}'), ${primary} from wfo.wfo_employee where employee_id = '${emp}'`)

// ---- file 59
let db = await fresh()
let e = await err(await fresh({ f59: false }), F60); ok('file 60 stops when file 59 is not applied', e && /file 59/.test(e.message), e && e.message)
e = await err(db, F59); ok('file 59 applies', !e, e && e.message)
ok('US has 51 places and India 36', (await val(db, `select count(*) from admin.state where country_id = 2`)) == 51 && (await val(db, `select count(*) from admin.state where country_id = 1`)) == 36)
ok('85 rows were added to the 2 existing ones (87)', (await val(db, `select count(*) from admin.state`)) == 87)
ok('AZ and TG are exactly as they were (ids 1 and 2, names, status)', (await val(db, `select count(*) from admin.state where (state_id, state_code, state_name) in ((1, 'AZ', 'Arizona'), (2, 'TG', 'Telangana'))`)) == 2)
ok('DNHDD is DH', (await val(db, `select state_name from admin.state where state_code = 'DH'`)) === 'Dadra and Nagar Haveli and Daman and Diu')
ok('TN exists once in each country (Tamil Nadu and Tennessee)', (await val(db, `select string_agg(country_id || ':' || state_name, ',' order by country_id) from admin.state where state_code = 'TN'`)) === '1:Tamil Nadu,2:Tennessee')
ok('DC is in the US list, state ids are unique', (await val(db, `select count(*) from admin.state where state_code = 'DC' and country_id = 2`)) == 1 && (await val(db, `select count(distinct state_id) from admin.state`)) == 87)
e = await err(db, F59); ok('applying 59 twice is refused (ledger)', e && /already applied/.test(e.message))
await db.exec(`delete from supabase_migrations.schema_migrations where version = '20261112270000'`)
e = await err(db, F59); ok('and re-running the inserts adds nothing (idempotent)', !e && (await val(db, `select count(*) from admin.state`)) == 87, e && e.message)

// ---- file 60
e = await err(db, F60); ok('file 60 applies', !e, e && e.message)
ok('one draft platform row per place: 87', (await val(db, `select count(*) from mfin.wage_tax_rule where organization_id is null and status = 'draft'`)) == 87)
ok('ONLY AK FL NV NH SD TN TX WA WY (US) carry method NONE and rate 0', (await val(db, `select string_agg(state_code, ',' order by state_code) from mfin.wage_tax_rule where method is not null or rate is not null`)) === 'AK,FL,NH,NV,SD,TN,TX,WA,WY' && (await val(db, `select count(*) from mfin.wage_tax_rule where method = 'NONE' and rate = 0 and country_code = 'US'`)) == 9)
ok('Tamil Nadu (IN, TN) has no method, Tennessee (US, TN) has NONE', (await val(db, `select method is null from mfin.wage_tax_rule where country_code = 'IN' and state_code = 'TN'`)) === true && (await val(db, `select method from mfin.wage_tax_rule where country_code = 'US' and state_code = 'TN'`)) === 'NONE')
ok('no slab and no approved rule seeded; seed types are right', (await val(db, `select count(*) from mfin.wage_tax_slab`)) == 0 && (await val(db, `select count(*) from mfin.wage_tax_rule where status = 'approved'`)) == 0 && (await val(db, `select count(*) from mfin.wage_tax_rule where (country_code = 'US') <> (tax_type = 'STATE_INCOME_TAX')`)) == 0)
e = await err(db, F60); ok('applying 60 twice is refused', e && /already applied/.test(e.message))
await addr(db, E_AZ, ['US', 'AZ']); await addr(db, E_TX, ['US', 'TX']); await addr(db, E_KA, ['IN', 'KA']); await addr(db, E_CA, ['US', 'CA']); await db.exec(`insert into wfo.wfo_employee_address (organization_id, employee_id, state_id, is_primary) values (181, '${E_NOSTATE}', null, true)`)
await addr(db, E_NOADDR, ['US', 'AZ'], false)

// estimate: the four outcomes + extras
let r = await est(db, E_NOADDR, 5000); ok('NO_STATE: no primary address', r.v?.ok === false && r.v.reason === 'NO_STATE', JSON.stringify(r))
r = await est(db, E_NOSTATE, 5000); ok('NO_STATE: primary address without a state', r.v?.reason === 'NO_STATE')
r = await est(db, E_KA, 5000); ok('NO_RULE: a place with an empty draft says so (draft_empty)', r.v?.reason === 'NO_RULE' && r.v.rule_status === 'draft_empty' && r.v.state_code === 'KA' && r.v.verified === false, JSON.stringify(r))
r = await est(db, E_TX, 5000); ok('found, NOT verified: TX NONE draft gives 0 and verified=false', r.v?.ok === true && r.v.amount === 0 && r.v.verified === false && r.v.rule_status === 'draft' && r.v.method === 'NONE', JSON.stringify(r))
// elected percent: AZ
let az = await save(db, await ruleId(db, 'US', 'AZ'), { method: 'ELECTED_PERCENT', allowed_percents: [0.5, 1, 1.5, 2, 2.5, 3, 3.5], effective_from: '2026-01-01' })
ok('editing a platform seed adds the organization\'s OWN draft (copy on write); the seed is untouched', !az.e && az.v.is_platform === false && az.v.status === 'draft' && (await val(db, `select method is null from mfin.wage_tax_rule where organization_id is null and state_code = 'AZ' and country_code = 'US'`)) === true, JSON.stringify(az))
ok('the platform seed for AZ was not changed', (await val(db, `select count(*) from mfin.wage_tax_rule where state_code = 'AZ' and country_code = 'US'`)) == 2)
r = await est(db, E_AZ, 10000); ok('NO_ELECTION: the employee has made no A-4 election', r.v?.ok === false && r.v.reason === 'NO_ELECTION' && r.v.verified === false, JSON.stringify(r))
await db.exec(`insert into wfo.wfo_employee_tax_profile (employee_id, country_code, state_code, state_election_percent, effective_from) values ('${E_AZ}', 'US', 'AZ', 2.5, '2026-01-01')`)
r = await est(db, E_AZ, 10000); ok('found, not verified: draft AZ rule with election 2.5 gives 250 and verified=false', r.v?.ok === true && r.v.amount === 250 && r.v.verified === false && r.v.election_percent === 2.5, JSON.stringify(r))
await db.exec(`update wfo.wfo_employee_tax_profile set state_election_percent = 2.7 where employee_id = '${E_AZ}'`)
r = await est(db, E_AZ, 10000); ok('ELECTION_NOT_ALLOWED when the election is not in the allowed list', r.v?.reason === 'ELECTION_NOT_ALLOWED', JSON.stringify(r))
await db.exec(`update wfo.wfo_employee_tax_profile set state_election_percent = 2.5 where employee_id = '${E_AZ}'`)
let ap = await approve(db, az.v.rule_id); ok('approval refused without a source note', ap.e && /where the rule comes from/.test(ap.e.message), ap.e && ap.e.message)
await save(db, az.v.rule_id, { source_note: 'Arizona Form A-4 instructions' })
ok('the own draft is edited IN PLACE (still one own row)', (await val(db, `select count(*) from mfin.wage_tax_rule where organization_id = 181 and state_code = 'AZ'`)) == 1)
ap = await approve(db, az.v.rule_id); ok('approved: ok, APPROVER recorded, immutable afterwards', !ap.e && ap.v.status === 'approved' && ap.v.approved_at, ap.e && ap.e.message)
r = await est(db, E_AZ, 10000); ok('found AND verified after approval: 250, verified=true, rule_status approved', r.v?.ok === true && r.v.amount === 250 && r.v.verified === true && r.v.rule_status === 'approved')
e = await err(db, `update mfin.wage_tax_rule set rate = 1 where rule_id = '${az.v.rule_id}'`); ok('an approved rule cannot be updated (trigger)', e && /cannot be changed/.test(e.message))
e = await err(db, `delete from mfin.wage_tax_rule where rule_id = '${az.v.rule_id}'`); ok('an approved rule cannot be deleted', e && /cannot be changed/.test(e.message))
e = await err(db, `delete from mfin.wage_tax_rule where organization_id is null and state_code = 'TX'`); ok('a platform seed cannot be deleted', e && /Platform tax rules cannot be deleted/.test(e.message), e && e.message)
let nr = await save(db, az.v.rule_id, { effective_from: '2026-01-01', allowed_percents: [1, 2] }); ok('a replacement must start after the rule it replaces', nr.e && /must start after/.test(nr.e.message), nr.e && nr.e.message)
nr = await save(db, az.v.rule_id, { effective_from: '2027-01-01', allowed_percents: [1, 2, 2.5] }); ok('editing an approved rule adds a NEW dated draft row (history kept)', !nr.e && nr.v.status === 'draft' && nr.v.effective_from === '2027-01-01' && (await val(db, `select count(*) from mfin.wage_tax_rule where organization_id = 181 and state_code = 'AZ'`)) == 2, nr.e && nr.e.message)
r = await est(db, E_AZ, 10000, ADMIN, '2027-03-01'); ok('on a date after the new draft starts, the APPROVED older rule still wins over a newer draft', r.v?.rule_id === az.v.rule_id && r.v.verified === true)
let sl = await db.exec(`insert into mfin.wage_tax_slab (rule_id, from_amount, amount) values ('${az.v.rule_id}', 0, 1)`).catch((x) => x); ok('a slab cannot be added to an approved rule', sl && /cannot be changed/.test(sl.message), sl && sl.message)
// flat percent (CA, own rule) approved
let ca = await save(db, null, { country_code: 'US', state_code: 'CA', method: 'FLAT_PERCENT', rate: 4, effective_from: '2026-01-01', source_note: 'Test fixture' }); ok('a brand-new own rule for a place with a platform seed', !ca.e && ca.v.status === 'draft', ca.e && ca.e.message)
await approve(db, ca.v.rule_id); r = await est(db, E_CA, 2500); ok('FLAT_PERCENT 4% of 2500 = 100, verified', r.v?.amount === 100 && r.v.verified === true, JSON.stringify(r))
// slabs (India PT)
let ka = await save(db, null, { country_code: 'IN', state_code: 'KA', method: 'SLAB_AMOUNT', effective_from: '2026-01-01', source_note: 'Test fixture', slabs: [{ from_amount: 0, to_amount: 24999.99, amount: 0 }, { from_amount: 25000, amount: 200 }] })
ok('a slab rule saves with its slabs nested', !ka.e && ka.v.slabs.length === 2, ka.e && ka.e.message)
await approve(db, ka.v.rule_id); r = await est(db, E_KA, 30000); ok('SLAB_AMOUNT: gross 30000 falls in the open band = 200', r.v?.ok === true && r.v.amount === 200 && r.v.country_code === 'IN' && r.v.tax_type === 'PROFESSIONAL_TAX', JSON.stringify(r))
r = await est(db, E_KA, 10000); ok('gross 10000 falls in the first band = 0', r.v?.amount === 0)
let bad = await save(db, null, { country_code: 'IN', state_code: 'MH', method: 'SLAB_AMOUNT', effective_from: '2026-01-01', source_note: 'x', slabs: [{ from_amount: 0, to_amount: 100, amount: 1 }, { from_amount: 50, amount: 2 }] })
ap = await approve(db, bad.v.rule_id); ok('overlapping slabs are refused at approval', ap.e && /overlap/.test(ap.e.message), ap.e && ap.e.message)
bad = await save(db, null, { country_code: 'IN', state_code: 'GJ', method: 'SLAB_AMOUNT', effective_from: '2026-01-01', source_note: 'x' }); ap = await approve(db, bad.v.rule_id); ok('a slab rule with no slabs is refused at approval', ap.e && /at least one slab/.test(ap.e.message))
bad = await save(db, null, { country_code: 'US', state_code: 'NY', method: 'FLAT_PERCENT', effective_from: '2026-01-01', source_note: 'x' }); ap = await approve(db, bad.v.rule_id); ok('a flat rule with no rate is refused at approval', ap.e && /needs a rate/.test(ap.e.message))
bad = await save(db, null, { country_code: 'US', state_code: 'OR', method: 'ELECTED_PERCENT', effective_from: '2026-01-01', source_note: 'x' }); ap = await approve(db, bad.v.rule_id); ok('an elected rule with no allowed percents is refused at approval', ap.e && /percentages an employee may choose/.test(ap.e.message))
bad = await save(db, null, { country_code: 'US', state_code: 'WA', method: 'NONE', rate: 3, effective_from: '2026-01-01' }); ok('NONE with a rate other than 0 is refused', bad.e && /rate of 0/.test(bad.e.message), bad.e && bad.e.message)
bad = await save(db, null, { country_code: 'US', state_code: 'ZZ', method: 'NONE' }); ok('an unknown state is refused', bad.e && /state or union territory/.test(bad.e.message))
bad = await save(db, null, { country_code: 'US', state_code: 'CA', method: 'FLAT_PERCENT', rate: 120 }); ok('a rate over 100 is refused', bad.e && /between 0 and 100/.test(bad.e.message))
bad = await save(db, null, { country_code: 'US', state_code: 'CA', method: 'FLAT_PERCENT', rate: 5, effective_from: '2026-01-01' }); ok('a second own rule on the same start date is refused with a sentence', bad.e && /already has a rule/.test(bad.e.message), bad.e && bad.e.message)
bad = await save(db, null, { country_code: 'US', state_code: 'CA', bogus: 1 }); ok('an unknown field is refused', bad.e && /Unknown field/.test(bad.e.message))
// list and filters
let l = await list(db); ok('list returns platform and own rows with slabs nested', l.v?.rows.length > 87, l.e && l.e.message)
l = await list(db, { country: 'IN', status: 'approved' }); ok('filters by country and status', l.v.rows.length === 1 && l.v.rows[0].state_code === 'KA')
l = await list(db, { state: 'TX' }); ok('filters by state', l.v.rows.length === 1)
l = await list(db, { status: 'weird' }); ok('a bad status filter is refused', l.e && /draft or approved/.test(l.e.message))
// access
ap = await approve(db, nr.v.rule_id, READER); ok('a reader cannot approve (APPROVE needed)', ap.e && /APPROVE permission/.test(ap.e.message), ap.e && ap.e.message)
bad = await save(db, null, { country_code: 'US', state_code: 'NY' }, READER); ok('a reader cannot save', bad.e && /CREATE permission/.test(bad.e.message))
l = await list(db, {}, READER); ok('a reader can list', !l.e)
l = await list(db, {}, NOBODY); ok('a user with no grant cannot list', l.e && /READ permission/.test(l.e.message))
l = await rpc(db, ADMIN, `mfin.fn_wage_tax_rules_list(182, '{}'::jsonb)`); ok('another organization is refused (42501)', l.e && l.e.code === '42501')
r = await est(db, E_TX, 100, HRU); ok('HR (READ on WFO_HR_EMP_TAX) can run the estimate without any MFIN grant', r.v?.ok === true)
r = await est(db, E_TX, 100, NOBODY); ok('no grant: the estimate is refused', r.e && /READ permission on tax rules/.test(r.e.message))
r = await est(db, E_OTHER, 100); ok('estimate for another organization\'s employee is refused', r.e && r.e.code === '42501')
r = await est(db, E_TX, -1); ok('a negative gross is refused', r.e && /0 or more/.test(r.e.message))
await db.exec(`set role anon`); e = await err(db, `select mfin.fn_state_tax_estimate('${E_TX}', 1)`); ok('anon cannot run the estimate', e && /permission denied/.test(e.message)); await db.exec('reset role')
await db.exec(`grant usage on schema mfin to authenticated; set role authenticated; set test.uid='${ADMIN}'`); e = await err(db, `select * from mfin.wage_tax_rule`); ok('authenticated cannot read the table directly', e && /permission denied/.test(e.message)); await db.exec('reset role')
// SNAPSHOT / VERIFY
let verr = null
for (const stmt of [...S59.split(/;\s*\n/), ...V59.split(/;\s*\n/), ...S60.split(/;\s*\n/), ...V60.split(/;\s*\n/)].map((s) => s.replace(/^(\s*--.*\n)+/, '').trim()).filter((s) => /^select/i.test(s))) {
  try { await db.query(stmt) } catch (x) { verr = x; console.log('SQL ERR', x.message, stmt.slice(0, 80)) }
}
ok('every SNAPSHOT and VERIFY statement runs', !verr)
// rollbacks
e = await err(db, R59); ok('59 rollback refuses while file 60 exists', e && /roll back file 60 first/.test(e.message), e && e.message)
e = await err(db, R60); ok('60 rollback refuses while own rules exist', e && /WTR_ROLLBACK_DATA/.test(e.message), e && e.message)
const d2 = await fresh({ f59: true }); await err(d2, F60)
e = await err(d2, R60); ok('60 rollback runs on a clean database', !e && (await val(d2, `select to_regclass('mfin.wage_tax_rule') is null`)) === true, e && e.message)
await addr(d2, E_TX, ['US', 'TX'])
e = await err(d2, R59); ok('59 rollback refuses while an address uses an added state', e && /STATE_ROLLBACK_DATA/.test(e.message), e && e.message)
await d2.exec(`delete from wfo.wfo_employee_address`)
e = await err(d2, R59); ok('59 rollback removes the 85 added rows and keeps AZ and TG', !e && (await val(d2, `select count(*) from admin.state`)) == 2, e && e.message)
e = await err(d2, F59); ok('59 applies again after rollback', !e, e && e.message)
// 60g
const d3 = await fresh({ f59: true }); await err(d3, F60)
await d3.exec(`
  insert into admin.role values (1, 'MFIN_ADMIN', true), (2, 'HRADMIN', true); insert into admin.application_interface values (159, 'MFIN_PAYROLL_STATUTORY', true);
  insert into admin.privilege values (1,'READ'),(2,'CREATE'),(3,'UPDATE'),(4,'APPROVE'),(5,'FULL_ACCESS'); insert into admin.role_interface_privilege values (1, 159, 5, 'ALLOW', true);`)
e = await err(d3, G60); ok('60g applies', !e, e && e.message)
const gr = async (role) => val(d3, `select string_agg(p.privilege_code, ',' order by p.privilege_code) from admin.role_interface_privilege rip join admin.role r using (role_id) join admin.privilege p using (privilege_id) where r.role_code = '${role}'`)
ok('MFIN_ADMIN: READ, CREATE, UPDATE, APPROVE added beside FULL_ACCESS; HRADMIN: READ', (await gr('MFIN_ADMIN')) === 'APPROVE,CREATE,FULL_ACCESS,READ,UPDATE' && (await gr('HRADMIN')) === 'READ', await gr('MFIN_ADMIN'))
e = await err(d3, G60); ok('60g twice adds nothing', !e && (await val(d3, `select count(*) from admin.role_interface_privilege`)) == 6)
e = await err(d3, RG60); ok('60g rollback removes what it added and keeps FULL_ACCESS', !e && (await gr('MFIN_ADMIN')) === 'FULL_ACCESS' && (await gr('HRADMIN')) === null, e && e.message)
await d3.exec(`set test.valid = 'no'`); e = await err(d3, G60); ok('60g section B names the validator refusal when HRADMIN is not allowed', e && /Delete SECTION B/.test(e.message), e && e.message)
console.log(`\n${pass} passed, ${fail} failed`); process.exit(fail ? 1 : 0)

/* global process, console, URL */
// Local PGlite test for 20261106120000_wfo_journey_start_checks_PROPOSED.sql (and its rollback). NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/journey_start_checks_pglite.mjs
// The live fn_start_employee_journey is replaced here by a stand-in with the same signature, the same episode-calculation anchor
// and the same definer / organization / privilege clauses the preflight looks for; the test proves the inserted block refuses
// what it should, lets valid starts through, and that the rollback removes exactly the block.
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD = fs.readFileSync(A + '20261106120000_wfo_journey_start_checks_PROPOSED.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/20261106120000_wfo_journey_start_checks_PROPOSED_rollback.sql', 'utf8')

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}
const db = new PGlite()
const refusal = async (sql) => { try { await (/;\s*\S/.test(sql.trim().replace(/;\s*$/, '')) ? db.exec(sql) : db.query(sql)); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return String(e.message) } }

await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema wfo;
create table admin.country (country_id bigint primary key, country_code text, country_name text, status boolean default true);
insert into admin.country values (91, 'IN', 'India'), (1, 'US', 'United States');
create table admin.organization_location (id uuid primary key, organization_id bigint, country_id bigint);
insert into admin.organization_location values ('00000000-0000-0000-0000-0000000000a1', 221, 91);
create function admin.fn_caller_organization_id() returns bigint language sql as 'select 221::bigint';
create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as 'select true';
create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, hire_date date, employment_type text, work_location_id uuid);
insert into wfo.wfo_employee values
  ('00000000-0000-0000-0000-000000000001', 221, '2026-11-01', 'contractor', '00000000-0000-0000-0000-0000000000a1'),
  ('00000000-0000-0000-0000-000000000002', 221, '2026-11-01', 'employee', null),
  ('00000000-0000-0000-0000-000000000003', 221, null, null, null);
create table wfo.wfo_employee_process (employee_id uuid, employment_episode int);
create function wfo.fn_start_employee_journey(p_employee_id uuid, p_journey_type text, p_client_request_id uuid, p_context jsonb)
returns jsonb language plpgsql security definer set search_path = wfo, pg_temp as $f$
declare v_org bigint := admin.fn_caller_organization_id(); v_episode integer;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_ONBOARDING'], 'CREATE') then raise exception 'Not authorized'; end if;
  select coalesce(max(employment_episode), 0) + 1 into v_episode from wfo.wfo_employee_process where employee_id = p_employee_id;
  return jsonb_build_object('ok', true, 'episode', v_episode);
end $f$;
revoke all on function wfo.fn_start_employee_journey(uuid, text, uuid, jsonb) from public;
grant execute on function wfo.fn_start_employee_journey(uuid, text, uuid, jsonb) to authenticated;
`)

const start = (emp, ctx) => `select wfo.fn_start_employee_journey('00000000-0000-0000-0000-00000000000${emp}', 'ONBOARDING', gen_random_uuid(), '${JSON.stringify(ctx)}'::jsonb)`

await db.exec(FORWARD)
expect('forward applies once', (await db.query(`select pg_get_functiondef('wfo.fn_start_employee_journey(uuid,text,uuid,jsonb)'::regprocedure) ilike '%JOURNEY_START_CHECKS begin%' as ok`)).rows[0].ok, true)
expect('a second run is refused by name', (await refusal(FORWARD))?.includes('JOURNEY_CHECKS_ALREADY_APPLIED'), true)

// 1. hire date
expect('start date before the hire date is refused', (await refusal(start(1, { country_code: 'INDIA', worker_type: 'CONTRACTOR', planned_start_date: '2026-10-31' })))?.includes('earlier than the hire date'), true)
expect('effective date before the hire date is refused', (await refusal(start(1, { country_code: 'INDIA', worker_type: 'CONTRACTOR', effective_date: '2026-10-31' })))?.includes('effective date cannot be earlier'), true)
expect('start on the hire date is allowed', await refusal(start(1, { country_code: 'INDIA', worker_type: 'CONTRACTOR', planned_start_date: '2026-11-01', effective_date: '2026-11-01' })), null)
// 2. worker type
expect('employee as CONTRACTOR is refused', (await refusal(start(2, { country_code: 'US', worker_type: 'CONTRACTOR' })))?.includes('does not match the employee record'), true)
expect('employee as FULL_TIME is allowed', await refusal(start(2, { country_code: 'US', worker_type: 'FULL_TIME' })), null)
expect('contractor as C2C is allowed', await refusal(start(1, { country_code: 'INDIA', worker_type: 'C2C' })), null)
expect('contractor as FULL_TIME is refused', (await refusal(start(1, { country_code: 'INDIA', worker_type: 'FULL_TIME' })))?.includes('does not match'), true)
expect('no employment type: anything goes', await refusal(start(3, { country_code: 'US', worker_type: 'C2C', planned_start_date: '2020-01-01' })), null)
// 3. country from the work location
expect('US for an India work location is refused', (await refusal(start(1, { country_code: 'US', worker_type: 'CONTRACTOR' })))?.includes('work location'), true)

await db.exec(ROLLBACK)
expect('rollback removes the block', (await db.query(`select pg_get_functiondef('wfo.fn_start_employee_journey(uuid,text,uuid,jsonb)'::regprocedure) ilike '%JOURNEY_START_CHECKS%' as present`)).rows[0].present, false)
expect('after rollback the old behaviour is back', await refusal(start(2, { country_code: 'US', worker_type: 'CONTRACTOR' })), null)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

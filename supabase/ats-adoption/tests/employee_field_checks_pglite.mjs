/* global process, console, URL */
// Local PGlite test for 20261106131000_wfo_employee_field_checks_PROPOSED.sql (and its rollback). NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/employee_field_checks_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD = fs.readFileSync(A + '20261106131000_wfo_employee_field_checks_PROPOSED.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/20261106131000_wfo_employee_field_checks_PROPOSED_rollback.sql', 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const db = new PGlite()
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none open */ } return String(e.message) } }
const refused = async (sql, text) => ((await run(sql)) || '').includes(text)

await db.exec(`
create role authenticated; create role anon; create schema admin; create schema wfo;
create table admin.country (country_id bigint primary key, country_code text, country_name text, status boolean default true);
create table admin.state (state_id bigint primary key, country_id bigint, state_name text, status boolean default true);
create table admin.city (city_id bigint primary key, state_id bigint, city_name text, status boolean default true);
insert into admin.country values (1,'US','United States',true),(2,'IN','India',true),(3,'GB','United Kingdom',true);
insert into admin.state values (10,1,'New York',true),(20,2,'Telangana',true);
insert into admin.city values (100,10,'New York City',true),(200,20,'Hyderabad',true);
create table wfo.wfo_employee (employee_id int primary key, work_phone text, title text);
create table wfo.wfo_employee_personal (employee_id int primary key, personal_phone text, nationality text, date_of_birth date);
create table wfo.wfo_employee_contact (id serial primary key, employee_id int, contact_type text, contact_value text);
create table wfo.wfo_employee_address (id serial primary key, employee_id int, city_name text, postal_code text, country_id bigint, state_id bigint);
insert into wfo.wfo_employee values (1, '+1 (555) 010-0000', 'Analyst');  -- an old-format phone, before the checks
`)
await db.exec(FORWARD)
expect('second run refused by name', await refused(FORWARD, 'EMPLOYEE_FIELD_CHECKS_ALREADY_APPLIED'), true)

expect('old phone does not block an unrelated edit', await run(`update wfo.wfo_employee set title = 'Lead' where employee_id = 1`), null)
expect('changing work phone to 9 digits is refused', await refused(`update wfo.wfo_employee set work_phone = '555010000' where employee_id = 1`, '10 digits'), true)
expect('10-digit work phone is accepted', await run(`update wfo.wfo_employee set work_phone = '5550100000' where employee_id = 1`), null)
expect('empty work phone is accepted', await run(`insert into wfo.wfo_employee values (2, null, 'x'), (3, '', 'y')`), null)

expect('personal phone with letters refused', await refused(`insert into wfo.wfo_employee_personal values (1, '55501ABCDE', null, null)`, '10 digits'), true)
expect('nationality with digits refused', await refused(`insert into wfo.wfo_employee_personal values (1, null, 'Indian1', null)`, 'letters only'), true)
expect('nationality with a space accepted', await run(`insert into wfo.wfo_employee_personal values (1, '9876543210', 'New Zealander', null)`), null)
expect('date of birth in the future refused', await refused(`update wfo.wfo_employee_personal set date_of_birth = current_date + 1 where employee_id = 1`, '10 years'), true)
expect('date of birth 9 years ago refused', await refused(`update wfo.wfo_employee_personal set date_of_birth = (current_date - interval '9 years')::date where employee_id = 1`, '10 years'), true)
expect('date of birth exactly 10 years ago accepted', await run(`update wfo.wfo_employee_personal set date_of_birth = (current_date - interval '10 years')::date where employee_id = 1`), null)

expect('PHONE contact of 11 digits refused', await refused(`insert into wfo.wfo_employee_contact (employee_id, contact_type, contact_value) values (1, 'PHONE', '55501000001')`, '10 digits'), true)
expect('EMAIL contact is not checked as a phone', await run(`insert into wfo.wfo_employee_contact (employee_id, contact_type, contact_value) values (1, 'EMAIL', 'a@b.co')`), null)

expect('US postal of 6 digits refused', await refused(`insert into wfo.wfo_employee_address (employee_id, city_name, postal_code, country_id) values (1, 'New York City', '100011', 1)`, '5 digits'), true)
expect('India postal of 5 digits refused', await refused(`insert into wfo.wfo_employee_address (employee_id, city_name, postal_code, country_id) values (1, 'Hyderabad', '50003', 2)`, '6 digits'), true)
expect('Indian city under the US refused', await refused(`insert into wfo.wfo_employee_address (employee_id, city_name, postal_code, country_id) values (1, 'Hyderabad', '10001', 1)`, 'not a city of the selected country'), true)
expect('valid India address accepted', await run(`insert into wfo.wfo_employee_address (employee_id, city_name, postal_code, country_id) values (1, ' hyderabad ', '500003', 2)`), null)
expect('state filled from the matched city', (await db.query(`select state_id::int s from wfo.wfo_employee_address where country_id = 2`)).rows[0].s, 20)
expect('country with no listed cities is not city-checked', await run(`insert into wfo.wfo_employee_address (employee_id, city_name, postal_code, country_id) values (1, 'London', 'SW1A 1AA', 3)`), null)

await db.exec(ROLLBACK)
expect('rollback removes all triggers', (await db.query(`select count(*)::int n from pg_trigger where tgname like 'trg_wfo_employee%field_checks'`)).rows[0].n, 0)
expect('after rollback a 9-digit phone is accepted again', await run(`update wfo.wfo_employee set work_phone = '555010000' where employee_id = 1`), null)
console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

/* global process, console, URL */
// Local PGlite test for 20261109110000_mfin_other_vendor_one_time_supplier_PROPOSED.sql (and its rollback), against
// stand-ins with the live shapes. NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/mfin_other_vendor_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD = fs.readFileSync(A + '20261109110000_mfin_other_vendor_one_time_supplier_PROPOSED.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/20261109110000_mfin_other_vendor_one_time_supplier_PROPOSED_rollback.sql', 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const db = new PGlite()
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const one = async (sql) => (await db.query(sql)).rows[0]
const LE = '10000000-0000-4000-8000-000000000001', LE8 = '10000000-0000-4000-8000-000000000008', VEND = '20000000-0000-4000-8000-000000000001'

await db.exec(`
create role authenticated; create role anon; create schema admin; create schema mfin; create schema auth;
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', '00000000-0000-0000-0000-0000000000aa'), ('org', '7'), ('priv', 'yes'), ('pwd', 'no');
create function auth.uid() returns uuid language sql as $$ select v::uuid from admin.session where k = 'uid' $$;
create function admin.fn_caller_organization_id() returns bigint language sql as $$ select v::bigint from admin.session where k = 'org' $$;
create function admin.fn_session_must_change_password() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'priv' $$;
create function mfin.fn_mfin_assert_payload_keys(p jsonb, k text[], w text) returns void language plpgsql as $$
begin if exists (select 1 from jsonb_object_keys(p) x where x <> all(k)) then raise exception '% has an unknown key.', w; end if; end $$;
create table mfin.legal_entity (id uuid primary key, organization_id bigint, functional_currency_code char(3), status text default 'ACTIVE');
create table mfin.payment_term (id uuid primary key default gen_random_uuid(), organization_id bigint, term_code text, due_days int, status text default 'ACTIVE');
create table mfin.account (id uuid primary key default gen_random_uuid(), legal_entity_id uuid, account_code text);
create function mfin.fn_mfin_account_by_code(p_le uuid, p_sample uuid, p_code text) returns uuid language sql as $$ select id from mfin.account where legal_entity_id = p_le and account_code = p_code limit 1 $$;
create table mfin.vendor (id uuid primary key default gen_random_uuid(), organization_id bigint not null, legal_entity_id uuid not null, vendor_code text not null,
  vendor_name text not null, vendor_description text, default_currency_code char(3) not null, payment_term_id uuid not null, payable_account_id uuid not null,
  is_1099 boolean not null default false, w9_status text not null, status text not null default 'ACTIVE', created_by uuid not null, updated_by uuid not null);
create unique index vendor_org_code_norm_uq on mfin.vendor (organization_id, upper(btrim(vendor_code)));
create table mfin.ap_invoice (id uuid primary key default gen_random_uuid(), organization_id bigint, legal_entity_id uuid, vendor_id uuid, vendor_invoice_number text);
create unique index ap_invoice_vendor_ref_norm_uq on mfin.ap_invoice using btree (legal_entity_id, vendor_id, upper(btrim(vendor_invoice_number)));
create unique index ap_invoice_entity_vendor_number_uq on mfin.ap_invoice using btree (legal_entity_id, vendor_id, vendor_invoice_number);
create function mfin.fn_mfin_request_key(p jsonb) returns uuid language sql as $$ select nullif(p->>'requestId', '')::uuid $$;
create function mfin.fn_mfin_request_claim(t text, k uuid) returns jsonb language sql as $$ select null::jsonb $$;
create function mfin.fn_mfin_request_complete(t text, k uuid, o jsonb) returns void language sql as $$ select $$;
-- the core: refuses unknown header keys, exactly like the live allow-list
create function mfin.fn_mfin_create_ap_invoice_core(p_header jsonb, p_lines jsonb) returns uuid language plpgsql security definer set search_path = mfin, pg_temp as $$
declare v_id uuid; begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array['legalEntityId','vendorId','vendorInvoiceNumber'], 'The invoice header');
  insert into mfin.ap_invoice (organization_id, legal_entity_id, vendor_id, vendor_invoice_number)
  values (admin.fn_caller_organization_id(), (p_header->>'legalEntityId')::uuid, (p_header->>'vendorId')::uuid, p_header->>'vendorInvoiceNumber') returning id into v_id;
  return v_id; end $$;
create function mfin.fn_mfin_create_ap_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('AP_INVOICE', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('AP_INVOICE', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;
insert into mfin.legal_entity values ('${LE}', 7, 'INR'), ('${LE8}', 8, 'USD');
insert into mfin.account (legal_entity_id, account_code) values ('${LE}', '2000');
insert into mfin.payment_term (organization_id, term_code, due_days) values (7, 'NET30', 30), (7, 'DUE_ON_RECEIPT', 0);
insert into mfin.vendor (id, organization_id, legal_entity_id, vendor_code, vendor_name, default_currency_code, payment_term_id, payable_account_id, w9_status, created_by, updated_by)
  select '${VEND}', 7, '${LE}', 'AP', 'Anthropic', 'INR', (select id from mfin.payment_term limit 1), (select id from mfin.account limit 1), 'NOT_REQUIRED', auth.uid(), auth.uid();
`)
await db.exec(FORWARD)
expect('second run refused by name', ((await run(FORWARD)) || '').includes('OTHER_VENDOR_ALREADY_APPLIED'), true)

const ensure = (le = LE) => `select mfin.fn_mfin_ensure_other_vendor('{"legalEntityId":"${le}"}'::jsonb) as id`
const other = (await one(ensure())).id
const ov = await one(`select vendor_code, vendor_name, default_currency_code, w9_status, (select term_code from mfin.payment_term t where t.id = v.payment_term_id) term from mfin.vendor v where id = '${other}'`)
expect('creates the organization\'s Other vendor from its own records', ov, { vendor_code: 'OTHER', vendor_name: 'Other (one-time supplier)', default_currency_code: 'INR', w9_status: 'NOT_REQUIRED', term: 'DUE_ON_RECEIPT' })
expect('a second call returns the same vendor', (await one(ensure())).id, other)
expect('one Other vendor per organization', (await one(`select count(*)::int n from mfin.vendor where vendor_code = 'OTHER'`)).n, 1)
await db.exec(`update admin.session set v = '9' where k = 'org'`)
expect('another organization\'s legal entity cannot seed this one\'s Other vendor', ((await run(ensure(LE))) || '').includes('legal entity of this organization'), true)
expect('an organization\'s legal entity without an AP account is refused with the reason', ((await run(`update admin.session set v = '8' where k = 'org'; ${ensure(LE8)}`)) || '').includes('Accounts Payable'), true)
await db.exec(`update admin.session set v = '7' where k = 'org'`)
await db.exec(`update admin.session set v = 'no' where k = 'priv'`)
expect('without bill CREATE it is refused', ((await run(`select mfin.fn_mfin_ensure_other_vendor('{"legalEntityId":"${LE}"}'::jsonb)`)) || '').includes('permission'), true)
await db.exec(`update admin.session set v = 'yes' where k = 'priv'`)

const bill = (vendor, number, name) => `select mfin.fn_mfin_create_ap_invoice('${JSON.stringify({ legalEntityId: LE, vendorId: vendor, vendorInvoiceNumber: number, ...(name === undefined ? {} : { oneTimeSupplierName: name }) })}'::jsonb, '[]'::jsonb)`
expect('an Other bill without a supplier name is refused', ((await run(bill(other, '001'))) || '').includes('supplier'), true)
expect('an Other bill with a name is saved', await run(bill(other, '001', 'Ravi Electricals')), null)
expect('…and keeps the name', (await one(`select one_time_supplier_name n from mfin.ap_invoice where vendor_id = '${other}'`)).n, 'Ravi Electricals')
expect('a different one-time supplier may also send invoice 001', await run(bill(other, '001', 'Sri Lakshmi Traders')), null)
expect('the same one-time supplier cannot send 001 twice', ((await run(bill(other, '001', ' ravi electricals '))) || '').includes('duplicate key'), true)
expect('an ordinary vendor bill needs no name', await run(bill(VEND, 'A-1')), null)
expect('an ordinary vendor bill refuses a name', ((await run(bill(VEND, 'A-2', 'Someone'))) || '').includes('only for bills from the Other vendor'), true)
expect('an ordinary vendor still cannot repeat a number', ((await run(bill(VEND, 'A-1'))) || '').includes('duplicate key'), true)
expect('the name never reaches the core payload (its allow-list is unchanged)', (await one(`select count(*)::int n from mfin.ap_invoice`)).n, 3)

const verifyClash = (await db.query(`select count(*)::int n from (select 1 from mfin.ap_invoice i join mfin.vendor v on v.id = i.vendor_id where v.vendor_code = 'OTHER' group by i.legal_entity_id, i.vendor_invoice_number having count(*) > 1) x`)).rows[0].n
expect('VERIFY sees the pair that would block a rollback', verifyClash, 1)
expect('rollback refuses while that pair exists (as documented)', ((await run(ROLLBACK)) || '').includes('could not create unique index'), true)
await db.exec(`delete from mfin.ap_invoice where one_time_supplier_name = 'Sri Lakshmi Traders'`)
expect('rollback then succeeds', await run(ROLLBACK), null)
expect('…and the column and function are gone', (await one(`select to_regprocedure('mfin.fn_mfin_ensure_other_vendor(jsonb)') is null and not exists (select 1 from information_schema.columns where table_name = 'ap_invoice' and column_name = 'one_time_supplier_name') as ok`)).ok, true)
console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

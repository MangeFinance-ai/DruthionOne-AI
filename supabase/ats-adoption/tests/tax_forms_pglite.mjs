/* global process, console, URL */
// Local PGlite test for the tax forms files: 20261111093000_tax_forms_store and 20261111094000_tax_forms_navigation (PROPOSED, VERIFY, rollback),
// and the grants REVIEW file. Supabase's own pieces (auth, storage, the admin privilege resolver) are small stand-ins driven by a session table,
// so the test proves the files' own rules. NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/tax_forms_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const read = (f) => fs.readFileSync(A + f, 'utf8')
const STORE = read('20261111093000_tax_forms_store_PROPOSED.sql')
const STORE_RB = read('rollbacks/20261111093000_tax_forms_store_PROPOSED_rollback.sql')
const STORE_VERIFY = read('20261111093000_tax_forms_store_VERIFY.sql')
const NAV = read('20261111094000_tax_forms_navigation_PROPOSED.sql')
const NAV_RB = read('rollbacks/20261111094000_tax_forms_navigation_PROPOSED_rollback.sql')
const NAV_VERIFY = read('20261111094000_tax_forms_navigation_VERIFY.sql')
const GRANTS = read('20261111094000_tax_forms_grants_REVIEW.sql')
const STMT = read('20261111095000_tax_forms_statement_PROPOSED.sql')
const STMT_RB = read('rollbacks/20261111095000_tax_forms_statement_PROPOSED_rollback.sql')
const STMT_VERIFY = read('20261111095000_tax_forms_statement_VERIFY.sql')
const PARTA = read('20261111096000_tax_forms_generate_part_a_PROPOSED.sql')
const PARTA_RB = read('rollbacks/20261111096000_tax_forms_generate_part_a_PROPOSED_rollback.sql')
const PARTA_VERIFY = read('20261111096000_tax_forms_generate_part_a_VERIFY.sql')

let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

// People. E3 is the payroll person, who is also an employee.
const E1 = '10000000-0000-4000-8000-000000000001' // Mohit, 181
const E2 = '10000000-0000-4000-8000-000000000002' // Ananya, 181
const E3 = '10000000-0000-4000-8000-000000000003' // Uday (payroll), 181
const E9 = '10000000-0000-4000-8000-000000000009' // someone in 190
const EU = '10000000-0000-4000-8000-000000000010' // a US employee, 178
const P = '00000000-0000-0000-0000-0000000000aa'
const M = '00000000-0000-0000-0000-0000000000bb'
const AN = '00000000-0000-0000-0000-0000000000cc'
const O = '00000000-0000-0000-0000-0000000000dd'
const US = '00000000-0000-0000-0000-0000000000ee'
const WHO = { [P]: [181, E3], [M]: [181, E1], [AN]: [181, E2], [O]: [190, E9], [US]: [178, EU] }

const db = new PGlite()
await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema wfo; create schema auth; create schema storage; create schema supabase_migrations;
create table supabase_migrations.schema_migrations (version text primary key, name text);
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', ''), ('org', ''), ('emp', ''), ('pwd', 'no');
create function auth.uid() returns uuid language sql stable as $$ select nullif(v, '')::uuid from admin.session where k = 'uid' $$;
create function admin.fn_auth_user_is_active(uuid) returns boolean language sql stable as $$ select $1 is not null $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(v, '')::bigint from admin.session where k = 'org' $$;
create function wfo.fn_current_employee_id() returns uuid language sql stable as $$ select nullif(v, '')::uuid from admin.session where k = 'emp' $$;
create table admin.grant_stub (org bigint, uid uuid, code text, priv text);
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text default 'READ') returns boolean language sql stable security definer as $$
  select exists (select 1 from admin.grant_stub g where g.org = p_org and g.uid = auth.uid() and g.code = any (p_codes) and g.priv = p_priv) $$;
create table admin.privilege (privilege_id serial primary key, privilege_code text, status boolean default true);
insert into admin.privilege (privilege_code) values ('READ'), ('CREATE'), ('UPDATE'), ('APPROVE'), ('PUBLISH'), ('DOWNLOAD'), ('DELETE');
create table admin.country (country_id bigint primary key, country_code text);
insert into admin.country values (1, 'IN'), (2, 'US'), (3, 'GB');
create table admin.organization (organization_id bigint primary key, country_id bigint, organization_name text);
insert into admin.organization values (181, 1, 'DTS PVT LTD'), (178, 2, 'DTS LLC'), (190, 1, 'Other'), (200, 3, 'UK Ltd');
create table wfo.wfo_employee (employee_id uuid primary key, organization_id bigint, employee_number text, first_name text, last_name text, employment_status text);
insert into wfo.wfo_employee values ('${E1}', 181, 'EMP-000002', 'Mohit', 'Karthikeya', 'active'), ('${E2}', 181, 'EMP-000003', 'Ananya', 'Rao', 'active'),
  ('${E3}', 181, 'EMP-000001', 'Uday', 'D', 'active'), ('${E9}', 190, 'EMP-000009', 'Other', 'Org', 'active'), ('${EU}', 178, 'US-0001', 'Sam', 'Lee', 'active');
create table wfo.wfo_employee_tax_profile (employee_id uuid primary key, pan_last4 text, pan_enc bytea, tax_regime text);
insert into wfo.wfo_employee_tax_profile values ('${E1}', '234F', '\\x00', 'old'), ('${E2}', '871K', '\\x00', 'new');
create table storage.buckets (id text primary key, name text, public boolean, file_size_limit bigint, allowed_mime_types text[]);
create table storage.objects (bucket_id text, name text, metadata jsonb, primary key (bucket_id, name));
alter table storage.objects enable row level security;
create function storage.foldername(name text) returns text[] language sql immutable as $$
  select (string_to_array(name, '/'))[1:greatest(array_length(string_to_array(name, '/'), 1) - 1, 0)] $$;
-- for the navigation file and the REVIEW file
create table admin.application (application_id bigint primary key, application_code text, status boolean);
insert into admin.application values (4, 'MFIN', true), (5, 'WFO', true);
create table admin.application_module (module_id bigint primary key, application_id bigint, module_code text, status boolean);
insert into admin.application_module values (30, 4, 'MFIN_DOCUMENTS', true), (26, 4, 'MFIN_PAYROLL', true), (19, 5, 'WFO_MY_WORKSPACE', true);
create table admin.application_interface (interface_id serial primary key, application_id bigint, module_id bigint, parent_interface_id bigint, interface_code text,
  interface_name text, interface_description text, status boolean, interface_type text, route text, component_key text, is_navigable boolean, display_order int);
insert into admin.application_interface (application_id, module_id, interface_code, interface_name, status, interface_type, route, component_key, is_navigable, display_order) values
  (4, 30, 'MFIN_DOC_VAULT', 'Document Vault', true, 'PAGE', '/mfin/documents', 'mfin.documents.vault', true, 10),
  (5, 19, 'WFO_MY_PAYSLIPS', 'My Payslips', true, 'PAGE', '/wfo/payslips', 'wfo.payslips.my', true, 10),
  (5, 19, 'WFO_MY_LEAVE', 'My Leave', true, 'PAGE', '/wfo/leave', 'wfo.me.leave', true, 40);
create table admin.role (role_id serial primary key, role_code text, application_id bigint, organization_id bigint, status boolean default true);
insert into admin.role (role_code, application_id) values ('MFIN_ADMIN', 4), ('WFO_ADMIN', 5), ('PAYROLL_ADMIN', 4), ('EMPLOYEE', 5), ('HRMANAGER', 5);
create table admin.role_interface_privilege (role_id int, interface_id int, privilege_id int, effect text, status boolean);
create function admin.fn_is_valid_role_interface(p_role int, p_iface int) returns boolean language sql stable as $$
  select (select application_id from admin.role where role_id = p_role) = (select application_id from admin.application_interface where interface_id = p_iface) $$;
-- the live insert trigger of files 24 and 26, as far as this test needs it: the application's admin role gets the new page
create function admin.trg_admin_gets_page() returns trigger language plpgsql as $$ begin
  insert into admin.role_interface_privilege select r.role_id, new.interface_id, p.privilege_id, 'ALLOW', true from admin.role r, admin.privilege p
  where r.role_code = case new.application_id when 4 then 'MFIN_ADMIN' else 'WFO_ADMIN' end and p.privilege_code = 'READ';
  return new; end $$;
create trigger trg_admin_gets_page after insert on admin.application_interface for each row execute function admin.trg_admin_gets_page();
`)
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const q = async (sql, params = []) => { try { return { ok: (await db.query(sql, params)).rows[0] } } catch (e) { return { err: String(e.message), code: e.code } } }
const val = async (sql, params = []) => { const r = await q(sql, params); return r.ok ? Object.values(r.ok)[0] : r }
const as = async (uid, extra = {}) => {
  const [org, emp] = uid ? WHO[uid] : ['', '']
  await db.query(`update admin.session set v = $1 where k = 'uid'`, [uid || ''])
  await db.query(`update admin.session set v = $1 where k = 'org'`, [String(extra.org ?? org)])
  await db.query(`update admin.session set v = $1 where k = 'emp'`, [extra.emp ?? emp])
  await db.query(`update admin.session set v = $1 where k = 'pwd'`, [extra.pwd ? 'yes' : 'no'])
}
const grant = (uid, org, code, privs) => db.exec(privs.map((p) => `insert into admin.grant_stub values (${org}, '${uid}', '${code}', '${p}');`).join(''))
const putObject = (path, mime = 'application/pdf') => db.query(`insert into storage.objects values ('wfo-tax-forms', $1, $2::jsonb)`, [path, JSON.stringify({ mimetype: mime, size: 1234 })])

const upload = (emp, code, year, path, name = 'form.pdf') => q(`select wfo.fn_wfo_register_tax_form_upload($1::jsonb) as r`, [JSON.stringify({ employeeId: emp, formCode: code, taxYear: year, objectPath: path, fileName: name })])
const list = (year) => q(`select wfo.fn_wfo_tax_forms($1) as r`, [year])
const mine = () => q(`select wfo.fn_wfo_my_tax_forms() as r`)
const issue = (ids) => q(`select wfo.fn_wfo_issue_tax_forms($1::uuid[]) as r`, [ids])
const withdraw = (ids, reason) => q(`select wfo.fn_wfo_withdraw_tax_forms($1::uuid[], $2) as r`, [ids, reason])
const decide = (ids, d, reason = null) => q(`select wfo.fn_wfo_decide_tax_declarations($1::uuid[], $2, $3) as r`, [ids, d, reason])
const save = (code, year, answers) => q(`select wfo.fn_wfo_save_my_tax_declaration($1::jsonb) as r`, [JSON.stringify({ formCode: code, taxYear: year, answers })])
const submit = (id) => q(`select wfo.fn_wfo_submit_my_tax_declaration($1::uuid) as r`, [id])
const detail = (id) => q(`select wfo.fn_wfo_tax_form_detail($1::uuid) as r`, [id])
const file = (kind, id) => q(`select wfo.fn_wfo_tax_form_file($1, $2::uuid) as r`, [kind, id])
const proof = (form, path, section = 'rent') => q(`select wfo.fn_wfo_register_tax_form_proof($1::jsonb) as r`, [JSON.stringify({ taxFormId: form, objectPath: path, fileName: 'proof.pdf', section })])
const writable = (path) => val(`select wfo.fn_tax_form_object_writable($1)`, [path])
const readable = (path) => val(`select wfo.fn_tax_form_object_readable($1)`, [path])

// ── store: preflight, apply, verify ───────────────────────────────────────────
await db.exec(`insert into storage.buckets values ('wfo-tax-forms', 'wfo-tax-forms', false, 1, null)`)
expect('store preflight: an existing bucket refuses', /TAX_FORMS_STORE_DRIFT: storage bucket/.test((await run(STORE)) || ''), true)
await db.exec(`delete from storage.buckets`)
expect('store: applies', await run(STORE), null)
expect('store: applying again is refused by the ledger row', /already applied/.test((await run(STORE)) || ''), true)
const sv = (await db.query(STORE_VERIFY)).rows
const clientRows = sv.filter((r) => r.kind === 'client'), internalRows = sv.filter((r) => r.kind === 'internal')
expect('store verify: 14 client functions, all SECURITY DEFINER and authenticated-only', [clientRows.length, clientRows.every((r) => r.security_definer && r.authenticated_exec && !r.anon_exec && !r.public_exec)], [14, true])
expect('store verify: 6 internal functions, callable by no client role', [internalRows.length, internalRows.every((r) => r.security_definer && !r.authenticated_exec && !r.anon_exec && !r.public_exec)], [6, true])
expect('store verify: summary', sv.find((r) => r.kind === 'summary').fn, 'tables_rls=4 client_table_select=false bucket_private=true policies=2 ledger_row=true')

// ── grants used from here on (the REVIEW file is tested at the end) ──────────
await grant(P, 181, 'MFIN_TAX_FORMS', ['READ', 'CREATE', 'APPROVE', 'PUBLISH', 'DOWNLOAD'])
for (const u of [P, M, AN]) await grant(u, 181, 'WFO_MY_TAX_FORMS', ['READ', 'UPDATE', 'DOWNLOAD'])
await grant(O, 190, 'MFIN_TAX_FORMS', ['READ', 'CREATE', 'APPROVE', 'PUBLISH', 'DOWNLOAD'])
await grant(US, 178, 'WFO_MY_TAX_FORMS', ['READ', 'UPDATE', 'DOWNLOAD'])

// ── session rules ─────────────────────────────────────────────────────────────
await as(null)
expect('no session: 28000', (await list('2025-26')).code, '28000')
await as(P, { pwd: true })
expect('forced password change: 28000', (await list('2025-26')).code, '28000')
expect('forced password change: storage cannot write', await writable(`181/${E1}/forms/a.pdf`), false)
await as(P, { org: '' })
expect('no active organization: 42501', (await list('2025-26')).code, '42501')

// ── payroll list ──────────────────────────────────────────────────────────────
await as(P)
let r = await list('2025-26')
expect('payroll list: country IN, 3 employees of 181, PAN as last four only', [r.ok?.r?.country, r.ok?.r?.employees.length, r.ok?.r?.employees.map((e) => e.pan_last4), JSON.stringify(r.ok?.r).includes('pan_enc')],
  ['IN', 3, ['871K', '234F', null], false])
await as(M)
expect('an employee cannot open the payroll list: 42501', (await list('2025-26')).code, '42501')

// ── storage write rules ───────────────────────────────────────────────────────
await as(P)
expect('storage: payroll may store a form in an employee folder of its organization', await writable(`181/${E1}/forms/a.pdf`), true)
expect('storage: …not for an employee of another organization', await writable(`181/${E9}/forms/a.pdf`), false)
expect('storage: …not in another organization folder', await writable(`190/${E9}/forms/a.pdf`), false)
expect('storage: …not with a wrong depth', await writable(`181/forms/a.pdf`), false)
await as(M)
expect('storage: an employee cannot store a form', await writable(`181/${E1}/forms/a.pdf`), false)
expect('storage: an employee may store a proof in their own folder', await writable(`181/${E1}/proofs/p.pdf`), true)
expect('storage: …not in someone else\'s folder', await writable(`181/${E2}/proofs/p.pdf`), false)

// ── upload ────────────────────────────────────────────────────────────────────
await as(P)
const p1 = `181/${E1}/forms/f16a-1.pdf`
await putObject(p1)
r = await upload(E1, 'IN_FORM16_A', '2025-26', p1, 'Form16A_234F.pdf')
const f1 = r.ok?.r?.tax_form_id
expect('upload: recorded as prepared, version 1', [r.ok?.r?.status, r.ok?.r?.version, r.ok?.r?.origin], ['prepared', 1, 'uploaded'])
expect('upload: the same stored file twice → 23505', (await upload(E1, 'IN_FORM16_B', '2025-26', p1)).code, '23505')
expect('upload: a file in another employee folder → 23514', (await upload(E2, 'IN_FORM16_A', '2025-26', p1)).code, '23514')
expect('upload: a file not in storage → P0002', (await upload(E2, 'IN_FORM16_A', '2025-26', `181/${E2}/forms/none.pdf`)).code, 'P0002')
await putObject(`181/${E2}/forms/pic.png`, 'image/png')
expect('upload: not a PDF → 23514', (await upload(E2, 'IN_FORM16_A', '2025-26', `181/${E2}/forms/pic.png`)).code, '23514')
await putObject(`181/${E2}/forms/w2.pdf`)
expect('upload: a US form in an Indian organization → 23514', (await upload(E2, 'US_W2', '2025', `181/${E2}/forms/w2.pdf`)).code, '23514')
expect('upload: tax year 2025-27 → 22023', (await upload(E2, 'IN_FORM16_A', '2025-27', `181/${E2}/forms/w2.pdf`)).code, '22023')
expect('upload: a declaration cannot be uploaded → 23514', (await upload(E2, 'IN_FORM12BB', '2025-26', `181/${E2}/forms/w2.pdf`)).code, '23514')
expect('upload: an employee of another organization → 42501', (await upload(E9, 'IN_FORM16_A', '2025-26', `181/${E2}/forms/w2.pdf`)).code, '42501')
const p1b = `181/${E1}/forms/f16a-1b.pdf`
await putObject(p1b)
r = await upload(E1, 'IN_FORM16_A', '2025-26', p1b, 'Form16A_234F_fixed.pdf')
expect('upload: a second file for a prepared form replaces it (same row, still version 1)', [r.ok?.r?.tax_form_id === f1, r.ok?.r?.version, r.ok?.r?.file_name], [true, 1, 'Form16A_234F_fixed.pdf'])
await as(M)
expect('upload: an employee cannot upload → 42501', (await upload(E1, 'IN_FORM16_A', '2025-26', p1b)).code, '42501')

// ── what an employee sees before and after issue ──────────────────────────────
await as(M)
r = await mine()
expect('my forms: a prepared form is not visible to the employee', r.ok?.r?.forms.length, 0)
expect('storage: the employee cannot read a prepared form', await readable(p1b), false)
expect('detail: the employee cannot open a prepared form → 42501', (await detail(f1)).code, '42501')
expect('file: the employee cannot open a prepared form → 42501', (await file('form', f1)).code, '42501')
await as(P)
expect('storage: payroll reads it', await readable(p1b), true)
expect('storage: the replaced file is no longer readable by anyone', await readable(p1), false)

await as(M)
expect('issue: an employee cannot issue → 42501', (await issue([f1])).code, '42501')
await as(P)
r = await issue([f1])
expect('issue: payroll issues', r.ok?.r?.changed, 1)
expect('issue: issuing again names the form and refuses → 23514', [(await issue([f1])).code, /Form 1 of 1/.test((await issue([f1])).err || '')], ['23514', true])
await as(M)
r = await mine()
expect('my forms: the issued form is visible, PAN last four only', [r.ok?.r?.forms.map((f) => [f.form_code, f.status]), r.ok?.r?.employee?.pan_last4], [[['IN_FORM16_A', 'issued']], '234F'])
expect('storage: the employee reads their issued form', await readable(p1b), true)
r = await file('form', f1)
expect('file: the employee opens it, and it is logged as an employee download', [r.ok?.r?.object_path, await val(`select count(*)::int from wfo.wfo_tax_form_download_log where access = 'employee'`)], [p1b, 1])
await as(AN)
expect('storage: another employee cannot read it', await readable(p1b), false)
expect('file: another employee cannot open it → 42501', (await file('form', f1)).code, '42501')
expect('detail: another employee cannot open it → 42501', (await detail(f1)).code, '42501')
await as(O)
expect('detail: another organization → P0002', (await detail(f1)).code, 'P0002')
r = await list('2025-26')
expect('another organization lists nothing of 181', [r.ok?.r?.forms.length, r.ok?.r?.employees.length], [0, 1])

// ── withdraw and a new version ────────────────────────────────────────────────
await as(P)
const pX = `181/${E1}/forms/f16a-2.pdf`
await putObject(pX)
expect('upload while issued → 23514 (withdraw first)', /Withdraw it first/.test((await upload(E1, 'IN_FORM16_A', '2025-26', pX)).err || ''), true)
expect('withdraw: no reason → 23514', (await withdraw([f1], ' ')).code, '23514')
r = await withdraw([f1], 'Wrong TDS for Q3')
expect('withdraw: with a reason', r.ok?.r?.changed, 1)
await as(M)
expect('my forms: a withdrawn form disappears for the employee', (await mine()).ok?.r?.forms.length, 0)
expect('storage: …and its file is no longer readable by them', await readable(p1b), false)
await as(P)
r = await upload(E1, 'IN_FORM16_A', '2025-26', pX, 'Form16A_v2.pdf')
const f2 = r.ok?.r?.tax_form_id
expect('upload after withdrawal: version 2, pointing to version 1', [r.ok?.r?.version, r.ok?.r?.supersedes_id === f1, r.ok?.r?.status], [2, true, 'prepared'])
r = await detail(f1)
expect('detail: payroll sees the history of version 1, newest first', r.ok?.r?.history.map((h) => h.action), ['withdrawn', 'issued', 'replaced', 'uploaded'])

// ── all or nothing ────────────────────────────────────────────────────────────
r = await issue([f2, f1])
expect('issue: one withdrawn among the selection → error names form 2 of 2', [r.code, /Form 2 of 2/.test(r.err || '')], ['23514', true])
expect('issue: …and the other was not issued', await val(`select status from wfo.wfo_tax_form where tax_form_id = $1`, [f2]), 'prepared')
expect('issue: empty selection → 23514', (await issue([])).code, '23514')
expect('issue: a form listed twice → 23514', (await issue([f2, f2])).code, '23514')
await as(O)
expect('issue: a form of another organization → P0002', (await issue([f2])).code, 'P0002')

// ── declarations ──────────────────────────────────────────────────────────────
await as(M)
r = await save('IN_FORM12BB', '2025-26', { rent: { monthly: 25000, landlord_pan: 'ABCDE1234F' } })
const d1 = r.ok?.r?.tax_form_id
expect('12BB: the first save creates a draft', [r.ok?.r?.status, r.ok?.r?.origin, r.ok?.r?.answers?.rent?.monthly], ['draft', 'employee', 25000])
expect('12BB: a W-4 in an Indian organization → 23514', (await save('US_W4', '2025', { filing: 'single' })).code, '23514')
expect('12BB: an employer form cannot be saved as a declaration → 23514', (await save('IN_FORM16_A', '2025-26', { x: 1 })).code, '23514')
expect('12BB: answers that are not an object → 22023', (await q(`select wfo.fn_wfo_save_my_tax_declaration($1::jsonb)`, [JSON.stringify({ formCode: 'IN_FORM12BB', taxYear: '2025-26', answers: [1, 2] })])).code, '22023')
expect('12BB: answers over 20,000 characters → 22023', (await save('IN_FORM12BB', '2025-26', { note: 'x'.repeat(20001) })).code, '22023')
await as(P)
r = await list('2025-26')
expect('payroll does not see a draft that was never submitted', r.ok?.r?.forms.some((f) => f.tax_form_id === d1), false)
expect('payroll cannot open it either → 42501', (await detail(d1)).code, '42501')
expect('payroll cannot approve a draft → 23514', (await decide([d1], 'approve')).code, '23514')
await as(AN)
expect('another employee cannot submit it → 42501', (await submit(d1)).code, '42501')
await as(M)
await db.query(`insert into storage.objects values ('wfo-tax-forms', $1, '{"mimetype":"application/pdf","size":99}')`, [`181/${E1}/proofs/rent.pdf`])
r = await proof(d1, `181/${E1}/proofs/rent.pdf`)
const a1 = r.ok?.r?.attachment_id
expect('proof: added to a draft', [Boolean(a1), r.ok?.r?.section], [true, 'rent'])
expect('proof: a path outside my proofs folder → 23514', (await proof(d1, `181/${E2}/proofs/rent.pdf`)).code, '23514')
expect('proof: a bad section name → 22023', (await proof(d1, `181/${E1}/proofs/rent.pdf`, 'Rent Receipts!')).code, '22023')
r = await submit(d1)
expect('12BB: submitted', r.ok?.r?.status, 'submitted')
expect('12BB: cannot be saved while with payroll → 23514', (await save('IN_FORM12BB', '2025-26', { rent: { monthly: 1 } })).code, '23514')
await db.query(`insert into storage.objects values ('wfo-tax-forms', $1, '{"mimetype":"application/pdf","size":9}')`, [`181/${E1}/proofs/late.pdf`])
expect('proof: cannot be added while submitted → 23514', (await proof(d1, `181/${E1}/proofs/late.pdf`)).code, '23514')
await as(P)
expect('payroll sees the submitted declaration', (await list('2025-26')).ok?.r?.forms.some((f) => f.tax_form_id === d1 && f.status === 'submitted'), true)
expect('storage: payroll reads the proof', await readable(`181/${E1}/proofs/rent.pdf`), true)
expect('return: no reason → 23514', (await decide([d1], 'return', '')).code, '23514')
expect('decide: an unknown decision → 22023', (await decide([d1], 'maybe')).code, '22023')
r = await decide([d1], 'return', 'Add the landlord PAN card')
expect('return: with a reason', r.ok?.r?.changed, 1)
await as(M)
r = await mine()
expect('the employee sees it returned, with the reason', r.ok?.r?.forms.filter((f) => f.form_code === 'IN_FORM12BB').map((f) => [f.status, f.return_reason]), [['returned', 'Add the landlord PAN card']])
r = await save('IN_FORM12BB', '2025-26', { rent: { monthly: 25000, landlord_pan: 'ABCDE1234F' }, hra: true })
expect('save while returned: stays returned, answers updated', [r.ok?.r?.status, r.ok?.r?.answers?.hra], ['returned', true])
expect('resubmit', (await submit(d1)).ok?.r?.status, 'submitted')
await as(P)
expect('approve', (await decide([d1], 'approve')).ok?.r?.changed, 1)
await as(M)
r = await save('IN_FORM12BB', '2025-26', { rent: { monthly: 30000 } })
expect('saving an approved declaration reopens it as a draft, version 2', [r.ok?.r?.status, r.ok?.r?.version, r.ok?.r?.tax_form_id === d1], ['draft', 2, true])
r = await detail(d1)
expect('the employee sees the history without who did it', [r.ok?.r?.history[0].action, 'actor_auth_user_id' in (r.ok?.r?.history[0] || {})], ['reopened', false])
r = await file('proof', a1)
expect('file: the employee opens their own proof', r.ok?.r?.object_path, `181/${E1}/proofs/rent.pdf`)
await as(AN)
expect('file: another employee cannot open the proof → 42501', (await file('proof', a1)).code, '42501')
expect('proof: another employee cannot remove it → 42501', (await q(`select wfo.fn_wfo_remove_tax_form_proof($1::uuid)`, [a1])).code, '42501')
await as(M)
expect('proof: removed from my draft', (await q(`select wfo.fn_wfo_remove_tax_form_proof($1::uuid) as r`, [a1])).ok?.r?.removed, 1)
expect('storage: a removed proof is unreadable', await readable(`181/${E1}/proofs/rent.pdf`), false)

// ── payroll never decides its own declaration ────────────────────────────────
await as(P)
r = await save('IN_FORM12BB', '2025-26', { rent: { monthly: 1000 } })
const dP = r.ok?.r?.tax_form_id
await submit(dP)
r = await decide([dP], 'approve')
expect('payroll cannot approve its own declaration → 42501', [r.code, /your own declaration/.test(r.err || '')], ['42501', true])

// ── US organization ───────────────────────────────────────────────────────────
await as(US)
expect('US: a W-4 for 2025 is saved', (await save('US_W4', '2025', { filing_status: 'single' })).ok?.r?.status, 'draft')
expect('US: tax year 2025-26 → 22023', (await save('US_W4', '2025-26', { filing_status: 'single' })).code, '22023')
await db.exec(`update admin.organization set country_id = 3 where organization_id = 178`)
expect('a country other than India or the US → 23514', (await save('US_W4', '2025', { filing_status: 'single' })).code, '23514')
await db.exec(`update admin.organization set country_id = 2 where organization_id = 178`)

// ── navigation file ───────────────────────────────────────────────────────────
const nav = await run(NAV)
expect('nav: applies after the store', nav, null)
expect('nav: applying again is refused', /already applied/.test((await run(NAV)) || ''), true)
const nv = (await db.query(NAV_VERIFY)).rows
expect('nav verify: two rows as specified', nv.map((x) => [x.interface_code, x.module_code, x.route, x.component_key, x.display_order, Number(x.pages_in_module), x.roles, x.ledger_row]), [
  ['MFIN_TAX_FORMS', 'MFIN_DOCUMENTS', '/mfin/documents/tax-forms', 'mfin.documents.tax_forms', 20, 2, 'MFIN_ADMIN:READ', true],
  ['WFO_MY_TAX_FORMS', 'WFO_MY_WORKSPACE', '/wfo/tax-forms', 'wfo.me.tax-forms', 15, 3, 'WFO_ADMIN:READ', true]])

// ── grants REVIEW ─────────────────────────────────────────────────────────────
expect('grants review: applies', await run(GRANTS), null)
const gv = (await db.query(NAV_VERIFY)).rows.map((x) => x.roles)
expect('grants review: EMPLOYEE gets READ, UPDATE, DOWNLOAD on My tax forms; PAYROLL_ADMIN five privileges on Tax forms', gv, [
  'MFIN_ADMIN:READ, PAYROLL_ADMIN:APPROVE, PAYROLL_ADMIN:CREATE, PAYROLL_ADMIN:DOWNLOAD, PAYROLL_ADMIN:PUBLISH, PAYROLL_ADMIN:READ',
  'EMPLOYEE:DOWNLOAD, EMPLOYEE:READ, EMPLOYEE:UPDATE, WFO_ADMIN:READ'])
expect('grants review: running it twice adds nothing', [await run(GRANTS), await val(`select count(*)::int from admin.role_interface_privilege`)], [null, 10])


// ── Generate: the annual statement (20261111095000) ─────────────────────────
await db.exec(`
create schema mfin;
create table wfo.wfo_payroll_run (run_id uuid primary key, organization_id bigint, payroll_month date, period_start date);
create table wfo.wfo_payslip (payslip_id uuid primary key, organization_id bigint, employee_id uuid, run_id uuid, period_start date, currency_code text, gross_pay numeric, status text);
create table wfo.wfo_payslip_earning (earning_id serial primary key, payslip_id uuid, component_label text, earning_type text, amount numeric);
create table wfo.wfo_payslip_deduction (deduction_id serial primary key, payslip_id uuid, deduction_type text, statutory_code text, borne_by text, amount numeric);
create table wfo.wfo_payroll_authority (authority_id uuid primary key, organization_id bigint, name text, status boolean, statutory_codes text[], registration_number text, registration_label text, created_at timestamptz default now());
create table wfo.wfo_payroll_statutory_payment (payment_id serial primary key, authority_id uuid, run_id uuid, paid_on date, amount numeric, reference_number text, status text);
create table wfo.wfo_payroll_statutory_filing (filing_id serial primary key, authority_id uuid, period_start date, period_end date, filed_on date, acknowledgement_number text, status text);
create table mfin.invoice_template (organization_id bigint, template_type text, status text, is_default boolean, template_name text, issuer_display_name text, issuer_address_lines text[]);
insert into mfin.invoice_template values (181, 'PAYROLL', 'ACTIVE', true, 'Standard', 'DTS Private Limited', array['Plot 12, Gachibowli', 'Hyderabad 500032']);
insert into wfo.wfo_payroll_authority values ('20000000-0000-4000-8000-000000000001', 181, 'Income Tax (TDS)', true, array['TDS'], 'HYDD12345E', 'TAN');
insert into wfo.wfo_payroll_run values ('21000000-0000-4000-8000-000000000004', 181, '2025-04-01', '2025-04-01'), ('21000000-0000-4000-8000-000000000005', 181, '2025-05-01', '2025-05-01'),
  ('21000000-0000-4000-8000-000000000006', 181, '2025-06-01', '2025-06-01'), ('21000000-0000-4000-8000-000000000001', 181, '2026-01-01', '2026-01-01'), ('21000000-0000-4000-8000-000000000007', 181, '2026-04-01', '2026-04-01');
insert into wfo.wfo_payslip values
  ('22000000-0000-4000-8000-000000000004', 181, '${E1}', '21000000-0000-4000-8000-000000000004', '2025-04-01', 'INR', 50000, 'published'),
  ('22000000-0000-4000-8000-000000000005', 181, '${E1}', '21000000-0000-4000-8000-000000000005', '2025-05-01', 'INR', 50000, 'published'),
  ('22000000-0000-4000-8000-000000000006', 181, '${E1}', '21000000-0000-4000-8000-000000000006', '2025-06-01', 'INR', 50000, 'draft'),
  ('22000000-0000-4000-8000-000000000001', 181, '${E1}', '21000000-0000-4000-8000-000000000001', '2026-01-01', 'INR', 60000, 'published'),
  ('22000000-0000-4000-8000-000000000007', 181, '${E1}', '21000000-0000-4000-8000-000000000007', '2026-04-01', 'INR', 70000, 'published');
insert into wfo.wfo_payslip_earning (payslip_id, component_label, earning_type, amount) values
  ('22000000-0000-4000-8000-000000000004', 'Basic Salary', 'basic', 25000), ('22000000-0000-4000-8000-000000000004', 'House Rent Allowance', 'hra', 25000),
  ('22000000-0000-4000-8000-000000000005', 'Basic Salary', 'basic', 25000), ('22000000-0000-4000-8000-000000000005', 'House Rent Allowance', 'hra', 25000),
  ('22000000-0000-4000-8000-000000000006', 'Basic Salary', 'basic', 99999),
  ('22000000-0000-4000-8000-000000000001', 'Basic Salary', 'basic', 30000), ('22000000-0000-4000-8000-000000000001', 'House Rent Allowance', 'hra', 30000);
insert into wfo.wfo_payslip_deduction (payslip_id, deduction_type, statutory_code, borne_by, amount) values
  ('22000000-0000-4000-8000-000000000004', 'tds', 'TDS', 'employee', 2000), ('22000000-0000-4000-8000-000000000004', 'pf_employee', 'PF', 'employee', 1800),
  ('22000000-0000-4000-8000-000000000004', 'pt', 'PT', 'employee', 200), ('22000000-0000-4000-8000-000000000004', 'pf_employer', 'PF', 'employer', 1800),
  ('22000000-0000-4000-8000-000000000005', 'tds', 'TDS', 'employee', 2000),
  ('22000000-0000-4000-8000-000000000001', 'tds', 'TDS', 'employee', 3000);
insert into wfo.wfo_payroll_statutory_payment (authority_id, run_id, paid_on, amount, reference_number, status) values
  ('20000000-0000-4000-8000-000000000001', '21000000-0000-4000-8000-000000000004', '2025-05-07', 41000, 'CH-APR', 'recorded'),
  ('20000000-0000-4000-8000-000000000001', '21000000-0000-4000-8000-000000000005', '2025-06-07', 1, 'CH-VOID', 'voided');
insert into wfo.wfo_payroll_statutory_filing (authority_id, period_start, period_end, filed_on, acknowledgement_number, status) values
  ('20000000-0000-4000-8000-000000000001', '2025-04-01', '2025-06-30', '2025-07-31', 'ACK-Q1', 'recorded');
`)
expect('statement: preflight passes and the file applies', await run(STMT), null)
expect('statement: applying again is refused', /already applied/.test((await run(STMT)) || ''), true)
expect('statement verify: two functions, SECURITY DEFINER, authenticated-only, ledger row',
  (await db.query(STMT_VERIFY)).rows.map((x) => [x.security_definer, x.authenticated_exec, x.anon_exec, x.public_exec, x.ledger_row]), [[true, true, false, false, true], [true, true, false, false, true]])
const stmt = (emp, year) => q(`select wfo.fn_wfo_tax_form_statement($1::uuid, $2) as r`, [emp, year])
await as(P)
r = await stmt(E1, '2025-26')
const st = r.ok?.r
expect('statement: only published payslips of the year count (3), with gross, TDS, PF and PT totals',
  ['gross', 'tds', 'pf', 'pt', 'payslips'].map((k) => Number(st?.totals?.[k])), [160000, 7000, 1800, 200, 3])
expect('statement: earnings by component over the year (the draft payslip left out)', st?.components.map((c) => [c.label, Number(c.amount)]).sort(), [['Basic Salary', 80000], ['House Rent Allowance', 80000]])
expect('statement: quarters carry TDS, the 24Q receipt and recorded challans only', st?.quarters.map((x) => [x.quarter, Number(x.tds), x.receipt, x.challans.map((c) => c.reference)]),
  [['Q1', 4000, 'ACK-Q1', ['CH-APR']], ['Q2', 0, null, []], ['Q3', 0, null, []], ['Q4', 3000, null, []]])
expect('statement: employer name, address and TAN; employee PAN as last four only',
  [st?.employer.organization_name, st?.employer.address_lines, st?.employer.tan, st?.employee.pan_last4, JSON.stringify(st).includes('pan_enc')],
  ['DTS PVT LTD', ['Plot 12, Gachibowli', 'Hyderabad 500032'], 'HYDD12345E', '234F', false])
expect('statement: warns that tax is not computed and that no 12BB is approved', [st?.warnings.some((w) => /Tax is not computed/.test(w)), st?.warnings.some((w) => /No approved Form 12BB/.test(w)), st?.declaration], [true, true, null])
await db.exec(`update wfo.wfo_tax_form set status = 'approved' where form_code = 'IN_FORM12BB' and employee_id = '${E1}' and tax_year = '2025-26'`)
expect('statement: an approved 12BB is carried', (await stmt(E1, '2025-26')).ok?.r?.declaration?.rent?.monthly, 30000)
expect('statement: an employee without CREATE cannot generate → 42501', (await (async () => { await as(M); return stmt(E1, '2025-26') })()).code, '42501')
await as(P)
expect('statement: an employee of another organization → 42501', (await stmt(E9, '2025-26')).code, '42501')
expect('statement: a US-style year → 22023', (await stmt(E1, '2025')).code, '22023')
await db.exec(`update wfo.wfo_payroll_authority set status = false`)
expect('statement: no TDS authority is a warning, not an error', (await stmt(E1, '2025-26')).ok?.r?.warnings.some((w) => /No TDS authority/.test(w)), true)
await db.exec(`update wfo.wfo_payroll_authority set status = true`)
const gp = `181/${E1}/forms/statement.pdf`
await putObject(gp)
r = await q(`select wfo.fn_wfo_register_generated_tax_form($1::jsonb) as r`, [JSON.stringify({ employeeId: E1, formCode: 'IN_FORM16_B', taxYear: '2025-26', objectPath: gp, fileName: 'Form16B-draft.pdf' })])
expect('generated: recorded as Form 16 Part B, origin generated, prepared (not visible to the employee yet)',
  [r.ok?.r?.form_code, r.ok?.r?.status, await val(`select origin from wfo.wfo_tax_form where object_path = $1`, [gp])], ['IN_FORM16_B', 'prepared', 'generated'])
expect('generated: only Form 16 Part B → 23514', (await q(`select wfo.fn_wfo_register_generated_tax_form($1::jsonb)`, [JSON.stringify({ employeeId: E1, formCode: 'IN_FORM16_A', taxYear: '2025-26', objectPath: gp, fileName: 'x.pdf' })])).code, '23514')
await as(M)
expect('generated: an employee cannot register one → 42501', (await q(`select wfo.fn_wfo_register_generated_tax_form($1::jsonb)`, [JSON.stringify({ employeeId: E1, formCode: 'IN_FORM16_B', taxYear: '2024-25', objectPath: gp, fileName: 'x.pdf' })])).code, '42501')
await as(P)
const pa = `181/${E1}/forms/part-a.pdf`
await putObject(pa)
const regA = () => q(`select wfo.fn_wfo_register_generated_tax_form($1::jsonb) as r`, [JSON.stringify({ employeeId: E1, formCode: 'IN_FORM16_A', taxYear: '2024-25', objectPath: pa, fileName: 'Form16A-draft.pdf' })])
expect('part A: refused before file 096000', (await regA()).code, '23514')
expect('part A file: refuses a changed body (md5 guard)', await (async () => {
  await db.exec(`create or replace function wfo.fn_wfo_register_generated_tax_form(p_payload jsonb) returns jsonb language plpgsql security definer set search_path to 'wfo', 'pg_temp' as $x$ begin return null; end $x$`)
  const err = await run(PARTA)
  await run(STMT_RB); await run(STMT)
  return /is not the body 20261111095000 created/.test(err || '')
})(), true)
expect('part A file: applies on the 095000 body', await run(PARTA), null)
expect('part A verify', Object.values((await db.query(PARTA_VERIFY)).rows[0]), [true, true, false, true, true])
r = await regA()
expect('part A: a generated Part A is recorded, origin generated, prepared', [r.ok?.r?.form_code, r.ok?.r?.status, await val(`select origin from wfo.wfo_tax_form where object_path = $1`, [pa])], ['IN_FORM16_A', 'prepared', 'generated'])
expect('part A: a 12BA still cannot be generated → 23514', (await q(`select wfo.fn_wfo_register_generated_tax_form($1::jsonb)`, [JSON.stringify({ employeeId: E1, formCode: 'IN_FORM12BA', taxYear: '2024-25', objectPath: pa, fileName: 'x.pdf' })])).code, '23514')
expect('part A rollback: restores the Part B-only body', [await run(PARTA_RB), await val(`select md5(prosrc) from pg_proc where proname = 'fn_wfo_register_generated_tax_form'`)], [null, 'ce399345761442da13b7a334f8fb8c8c'])
expect('part A: re-applies after its rollback', await run(PARTA), null)
await run(PARTA_RB)
expect('statement rollback: removes both functions', [await run(STMT_RB), await val(`select to_regprocedure('wfo.fn_wfo_tax_form_statement(uuid, text)') is null`)], [null, true])
expect('statement: re-applies after its rollback', await run(STMT), null)
expect('store rollback: refused while the statement file is applied', /tax_forms_statement is still applied/.test((await run(STORE_RB)) || ''), true)
await run(STMT_RB)

// ── rollbacks ─────────────────────────────────────────────────────────────────
expect('store rollback: refused while the menu rows are applied', /navigation is still applied/.test((await run(STORE_RB)) || ''), true)
expect('nav rollback: removes the rows and their grants', [await run(NAV_RB), await val(`select count(*)::int from admin.application_interface where interface_code like '%TAX_FORMS'`),
  await val(`select count(*)::int from admin.role_interface_privilege`)], [null, 0, 0])
expect('store rollback: refused while forms exist', /tax form rows exist/.test((await run(STORE_RB)) || ''), true)
expect('store rollback: with the override line it goes through, and the bucket with files stays',
  [await run(STORE_RB.replace('-- v_override boolean := true;', 'v_override boolean := true;').replace('v_override boolean := false;\n', '')),
    await val(`select to_regclass('wfo.wfo_tax_form') is null`), await val(`select count(*)::int from storage.buckets`)], [null, true, 1])
await db.exec(`delete from storage.objects; delete from storage.buckets`)
expect('store: re-applies cleanly after the rollback', await run(STORE), null)

console.log(failed ? `\n${failed} FAILED` : '\nALL PASSED')
process.exit(failed ? 1 : 0)

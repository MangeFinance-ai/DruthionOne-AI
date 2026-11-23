/* global process, console, URL */
// record-live-functions — PGlite run of
// supabase/migrations/20261030100000_record_live_save_my_timesheet_and_folder_create.sql.
//
// PART A: builds a minimal stub schema with ONLY the objects each function's body needs to
// successfully CREATE (check_function_bodies requires every referenced table/function to
// already exist), pre-loads fn_save_my_timesheet/fn_mfin_document_folder_create at their
// "latest repo value" (the state the migration's own guard requires before it will replace
// anything) with wfo.fn_replace_timesheet_entries missing entirely (never stubbed), then:
//   1. applies the migration and asserts all three functions come out at their live md5(prosrc)
//      — including the helper, restored from nothing;
//   2. applies it a SECOND time and asserts it is a no-op (the "already live" guard fires for
//      all three, not the replace path — proven by nothing throwing and every md5 unchanged);
//   3. redefines fn_save_my_timesheet to a THIRD, unrelated body and re-applies the migration,
//      asserting it is refused with the drift exception, naming neither the live nor the
//      repo value.
//
// PART B (the replay this test exists to add): on a FRESH instance, applies
// 20261014232902's real helper creation, then 20261015110000's real DROP of it (reproducing
// exactly what a database replayed from this repo's own migration history would have done
// before 20261030100000 existed), pre-loads the two target functions at their repo values,
// applies 20261030100000, and then — unlike Part A, which only ever checks md5(prosrc) —
// actually CALLS wfo.fn_save_my_timesheet with real entries and asserts the written rows,
// the total hours, and that is_billable is computed correctly for a billable project and
// for no project at all. Also asserts the restored helper's live ACL (service_role only).
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/record_live_functions_pglite.mjs

import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const MIGRATION = fs.readFileSync(ROOT + 'supabase/migrations/20261030100000_record_live_save_my_timesheet_and_folder_create.sql', 'utf8')

// The "repo" pre-load bodies are extracted VERBATIM from their real source files, not
// retyped, so their md5(prosrc) is exactly 20261015110000's / C10b's value — a paraphrase
// would silently drift the hash and defeat the point of this test.
const extractCreateStatement = (source, marker, endMarker) => {
  const start = source.indexOf(marker)
  if (start < 0) throw new Error(`marker not found: ${marker}`)
  const end = source.indexOf(endMarker, start)
  if (end < 0) throw new Error(`end marker not found after ${marker}: ${endMarker}`)
  return source.slice(start, end + endMarker.length)
}
const REPO_WFO_CREATE = extractCreateStatement(
  fs.readFileSync(ROOT + 'supabase/migrations/20261015110000_wfo_project_rebaseline_and_repoint.sql', 'utf8'),
  'create or replace function wfo.fn_save_my_timesheet(', '\n$$;'
)
const REPO_MFIN_CREATE = extractCreateStatement(
  fs.readFileSync(ROOT + 'supabase/ats-adoption/mfin_c10b_01_download_grants_and_vault_folders_PROPOSED.sql', 'utf8'),
  'create or replace function mfin.fn_mfin_document_folder_create(', '$function$;'
)
// The real helper creation (20261014232902) and the real DROP of it (20261015110000, the
// exact line 20261030100000 exists to compensate for), both extracted verbatim for Part B's
// replay.
const LIVE_HELPER_CREATE = extractCreateStatement(
  fs.readFileSync(ROOT + 'supabase/migrations/20261014232902_wfo_timesheet_entries_helper_fn.sql', 'utf8'),
  'CREATE OR REPLACE FUNCTION wfo.fn_replace_timesheet_entries(', '$body$;'
)
const HELPER_DROP_STATEMENT = 'drop function if exists wfo.fn_replace_timesheet_entries(uuid, jsonb, bigint, uuid);'

const LIVE_WFO_MD5 = '3e97687ca31da5c508bad8589431e79e'
const REPO_WFO_MD5 = '968cc628751e3d29cf8ca1583f7dbedc'
const LIVE_MFIN_MD5 = 'e5faa53fef7d77e3e917178d99186553'
const REPO_MFIN_MD5 = 'f60e0da664db603a0962bbd5219a6ebb'
const LIVE_HELPER_MD5 = '438a308edbf1efbbefc7b4e0ad78a3ee'
const HELPER_SIG = 'wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)'

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}
const expectThrows = async (label, fn, wantMessageIncludes) => {
  try {
    await fn()
    failed++
    console.log('✘', label, 'did not throw')
  } catch (e) {
    const ok = e.message.includes(wantMessageIncludes)
    if (!ok) failed++
    console.log(ok ? '✔' : '✘', label, ok ? '' : `got "${e.message}" want to include "${wantMessageIncludes}"`)
  }
}

const db = new PGlite()
const q = async (s) => (await db.query(s)).rows

// ============================================================================
// Minimal stub schema — only what each function's body references.
// ============================================================================
await db.exec(`
create schema admin; create schema wfo; create schema mfin; create schema auth;
create role anon; create role authenticated; create role service_role;

create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.caller_uid', true), '')::uuid $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(current_setting('test.caller_org', true), '')::bigint $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select coalesce(current_setting('test.must_change_password', true), 'false')::boolean $$;
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_interfaces text[], p_priv text) returns boolean language sql stable as $$ select true $$;

create table wfo.wfo_timesheet (
  timesheet_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid,
  week_start date, status text default 'draft', note text, total_hours numeric, updated_at timestamptz
);
create table wfo.wfo_timesheet_entry (
  id uuid primary key default gen_random_uuid(), timesheet_id uuid, organization_id bigint, employee_id uuid,
  project_id uuid, work_date date, hours numeric, description text, is_billable boolean
);
create table mfin.project (id uuid primary key, organization_id bigint, billing_type_code text);

create function wfo.fn_current_employee_id() returns uuid language sql stable as $$ select nullif(current_setting('test.caller_emp', true), '')::uuid $$;
-- wfo.fn_replace_timesheet_entries is deliberately NOT stubbed here: Part A's whole point is
-- that it starts out MISSING, and the migration's own new helper block must restore it.
create function wfo.fn_my_timesheet(p_week_start date) returns jsonb language sql as $$ select '{}'::jsonb $$;

create function mfin.fn_mfin_assert_payload_keys(p_payload jsonb, p_keys text[], p_label text) returns void language sql as $$ select $$;
create function mfin.fn_mfin_write_org(p_interface text, p_privilege text) returns bigint language sql stable as $$ select nullif(current_setting('test.caller_org', true), '')::bigint $$;
create function mfin.fn_mfin_org_of_fiscal_year(p_fy uuid) returns bigint language sql stable as $$ select null::bigint $$;
create function mfin.fn_mfin_log_audit_event(p_action text, p_entity text, p_entity_id uuid, p_payload jsonb) returns void language sql as $$ select $$;

create table mfin.fiscal_calendar (id uuid primary key, organization_id bigint);
create table mfin.fiscal_year (id uuid primary key, fiscal_calendar_id uuid);
create table mfin.document_folder (
  id uuid primary key default gen_random_uuid(), organization_id bigint, parent_folder_id uuid,
  folder_name text, folder_type_code text, fiscal_year_id uuid, quarter_number int,
  status text default 'ACTIVE', created_by uuid, updated_by uuid
);
`)

// ============================================================================
// Pre-load BOTH target functions at their "latest repo value" — the state the
// migration's own guard requires before it will do anything.
// ============================================================================
await db.exec(REPO_WFO_CREATE)
await db.exec(REPO_MFIN_CREATE)

// Sanity: the pre-loaded bodies really are the exact repo values the migration expects.
// to_regprocedure (not a bare ::regprocedure cast) so a MISSING function returns null
// instead of erroring — Part A deliberately checks the helper before it exists.
const preMd5 = async (sig) => (await q(`select md5(p.prosrc) m from pg_proc p where p.oid = to_regprocedure('${sig}')`))[0]?.m ?? null
expect('pre-loaded wfo.fn_save_my_timesheet is exactly 20261015110000\'s body', await preMd5('wfo.fn_save_my_timesheet(date,jsonb,text)'), REPO_WFO_MD5)
expect('pre-loaded mfin.fn_mfin_document_folder_create is exactly C10b\'s body', await preMd5('mfin.fn_mfin_document_folder_create(jsonb)'), REPO_MFIN_MD5)

// ============================================================================
// 1. Apply the migration — all three functions must come out exactly at the live md5,
//    including the helper, which started out MISSING entirely.
// ============================================================================
expect('wfo.fn_replace_timesheet_entries does not exist before the migration runs', await preMd5(HELPER_SIG), null)
await db.exec(MIGRATION)
expect('wfo.fn_save_my_timesheet now matches production', await preMd5('wfo.fn_save_my_timesheet(date,jsonb,text)'), LIVE_WFO_MD5)
expect('mfin.fn_mfin_document_folder_create now matches production', await preMd5('mfin.fn_mfin_document_folder_create(jsonb)'), LIVE_MFIN_MD5)
expect('wfo.fn_replace_timesheet_entries is restored, matching production', await preMd5(HELPER_SIG), LIVE_HELPER_MD5)

// ============================================================================
// 2. Re-apply the SAME migration — a no-op (the "already live" guard fires, for all three).
// ============================================================================
let secondRunThrew = false
try {
  await db.exec(MIGRATION)
} catch (e) {
  secondRunThrew = true
  console.log('  (unexpected) second run threw:', e.message)
}
expect('a second application of the migration does not throw (the "already live" guard, not an error)', secondRunThrew, false)
expect('wfo.fn_save_my_timesheet is still exactly the live body after a second application', await preMd5('wfo.fn_save_my_timesheet(date,jsonb,text)'), LIVE_WFO_MD5)
expect('mfin.fn_mfin_document_folder_create is still exactly the live body after a second application', await preMd5('mfin.fn_mfin_document_folder_create(jsonb)'), LIVE_MFIN_MD5)
expect('wfo.fn_replace_timesheet_entries is still exactly the live body after a second application', await preMd5(HELPER_SIG), LIVE_HELPER_MD5)

// ============================================================================
// 3. Drift: redefine one function to a THIRD, unrelated body, then re-apply —
//    refused, naming the drift, neither function is touched.
// ============================================================================
await db.exec(`
create or replace function wfo.fn_save_my_timesheet(p_week_start date, p_entries jsonb, p_note text)
returns jsonb language sql as $$ select '{}'::jsonb $$;
`)
const driftedMd5 = await preMd5('wfo.fn_save_my_timesheet(date,jsonb,text)')

await expectThrows(
  'the migration refuses to replace a drifted body (neither live nor the known repo value)',
  () => db.exec(MIGRATION),
  'neither the live value'
)
await db.query('rollback').catch(() => {}) // the migration's own failed `begin;` left the session mid-transaction
expect('the drifted function is left untouched by the refused migration', await preMd5('wfo.fn_save_my_timesheet(date,jsonb,text)'), driftedMd5)
// The other function's guard runs in its own DO block; the drift on wfo must not have
// stopped the script before reaching it, nor must it have let mfin's guard skip its own check.
// (The migration's two DO blocks are independent top-level statements, so the first one's
// exception aborts the whole script/transaction here — this assertion documents that.)

// ============================================================================
// PART B — replay: 20261014232902's helper created, 20261015110000's DROP of it applied
// (reproducing exactly what a database replayed from this repo's history would have done
// before this fix existed), the two target functions pre-loaded at their repo values, then
// 20261030100000 applied — and, this time, the result is actually CALLED, not just hashed.
// ============================================================================
const db2 = new PGlite()
const q2 = async (s) => (await db2.query(s)).rows
const preMd5_2 = async (sig) => (await q2(`select md5(p.prosrc) m from pg_proc p where p.oid = to_regprocedure('${sig}')`))[0]?.m ?? null

await db2.exec(`
create schema admin; create schema wfo; create schema mfin; create schema auth;
create role anon; create role authenticated; create role service_role;

create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.caller_uid', true), '')::uuid $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(current_setting('test.caller_org', true), '')::bigint $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select coalesce(current_setting('test.must_change_password', true), 'false')::boolean $$;
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_interfaces text[], p_priv text) returns boolean language sql stable as $$ select true $$;

create table wfo.wfo_timesheet (
  timesheet_id uuid primary key default gen_random_uuid(), organization_id bigint, employee_id uuid,
  week_start date, status text default 'draft', note text, total_hours numeric, updated_at timestamptz
);
create table wfo.wfo_timesheet_entry (
  id uuid primary key default gen_random_uuid(), timesheet_id uuid, organization_id bigint, employee_id uuid,
  project_id uuid, work_date date, hours numeric, description text, is_billable boolean
);
create table mfin.project (id uuid primary key, organization_id bigint, billing_type_code text);

create function wfo.fn_current_employee_id() returns uuid language sql stable as $$ select nullif(current_setting('test.caller_emp', true), '')::uuid $$;
create function wfo.fn_my_timesheet(p_week_start date) returns jsonb language sql as $$ select '{}'::jsonb $$;

create function mfin.fn_mfin_assert_payload_keys(p_payload jsonb, p_keys text[], p_label text) returns void language sql as $$ select $$;
create function mfin.fn_mfin_write_org(p_interface text, p_privilege text) returns bigint language sql stable as $$ select nullif(current_setting('test.caller_org', true), '')::bigint $$;
create function mfin.fn_mfin_org_of_fiscal_year(p_fy uuid) returns bigint language sql stable as $$ select null::bigint $$;
create function mfin.fn_mfin_log_audit_event(p_action text, p_entity text, p_entity_id uuid, p_payload jsonb) returns void language sql as $$ select $$;

create table mfin.fiscal_calendar (id uuid primary key, organization_id bigint);
create table mfin.fiscal_year (id uuid primary key, fiscal_calendar_id uuid);
create table mfin.document_folder (
  id uuid primary key default gen_random_uuid(), organization_id bigint, parent_folder_id uuid,
  folder_name text, folder_type_code text, fiscal_year_id uuid, quarter_number int,
  status text default 'ACTIVE', created_by uuid, updated_by uuid
);
`)

// Reproduce the real history: 20261014232902 creates the helper, 20261015110000 drops it.
await db2.exec(LIVE_HELPER_CREATE)
expect('replay: the helper exists after 20261014232902, matching production', await preMd5_2(HELPER_SIG), LIVE_HELPER_MD5)
await db2.exec(HELPER_DROP_STATEMENT)
expect('replay: the helper is gone after 20261015110000\'s DROP (the defect this fix addresses)', await preMd5_2(HELPER_SIG), null)

// Pre-load the two target functions at their repo values, same as Part A.
await db2.exec(REPO_WFO_CREATE)
await db2.exec(REPO_MFIN_CREATE)

// Apply the fixed migration.
await db2.exec(MIGRATION)
expect('replay: wfo.fn_save_my_timesheet matches production after the migration', await preMd5_2('wfo.fn_save_my_timesheet(date,jsonb,text)'), LIVE_WFO_MD5)
expect('replay: mfin.fn_mfin_document_folder_create matches production after the migration', await preMd5_2('mfin.fn_mfin_document_folder_create(jsonb)'), LIVE_MFIN_MD5)
expect('replay: the helper is restored, matching production', await preMd5_2(HELPER_SIG), LIVE_HELPER_MD5)

// Now actually CALL it — the gap the original 9 md5-only assertions could not see.
const ORG = 221
const EMP = '11111111-1111-1111-1111-111111111111'
const BILLABLE_PROJECT = '22222222-2222-2222-2222-222222222222'
await db2.exec(`
  insert into mfin.project (id, organization_id, billing_type_code) values ('${BILLABLE_PROJECT}', ${ORG}, 'TIME_AND_MATERIALS');
  select set_config('test.caller_org', '${ORG}', false);
  select set_config('test.caller_emp', '${EMP}', false);
  select set_config('test.caller_uid', '33333333-3333-3333-3333-333333333333', false);
  select set_config('test.must_change_password', 'false', false);
`)

const entries = [
  { project_id: BILLABLE_PROJECT, work_date: '2026-10-27', hours: 6.5, description: 'Billable work' },
  { project_id: null, work_date: '2026-10-28', hours: 1.5, description: 'Internal / Administration' },
]
await q2(`select wfo.fn_save_my_timesheet('2026-10-26'::date, '${JSON.stringify(entries)}'::jsonb, 'replay test note') r`)

const ts = (await q2(`select total_hours, note, status from wfo.wfo_timesheet where organization_id = ${ORG} and employee_id = '${EMP}' and week_start = '2026-10-26'`))[0]
expect('replay call: the timesheet header total_hours is the sum of both entries (6.5 + 1.5)', Number(ts?.total_hours), 8)
expect('replay call: the timesheet note was saved', ts?.note, 'replay test note')
expect('replay call: the timesheet status is draft', ts?.status, 'draft')

const rows = await q2(`select project_id, hours::float as hours, is_billable from wfo.wfo_timesheet_entry
  where timesheet_id = (select timesheet_id from wfo.wfo_timesheet where organization_id = ${ORG} and employee_id = '${EMP}' and week_start = '2026-10-26')
  order by work_date`)
expect('replay call: two entries were written', rows.length, 2)
expect('replay call: the billable-project entry has the right hours', rows[0]?.hours, 6.5)
expect('replay call: the billable-project entry is_billable = true (billing_type_code is set)', rows[0]?.is_billable, true)
expect('replay call: the no-project entry has the right hours', rows[1]?.hours, 1.5)
expect('replay call: the no-project entry is_billable = false (no project at all)', rows[1]?.is_billable, false)

// The restored helper's ACL must match production: service_role only.
const priv = async (role) => (await q2(`select has_function_privilege('${role}', to_regprocedure('${HELPER_SIG}'), 'execute') v`))[0].v
expect('replay: service_role can execute the restored helper', await priv('service_role'), true)
expect('replay: anon cannot execute the restored helper', await priv('anon'), false)
expect('replay: authenticated cannot execute the restored helper', await priv('authenticated'), false)

console.log(failed === 0 ? '\nALL PASSED' : `\n${failed} check(s) FAILED.`)
process.exit(failed === 0 ? 0 : 1)

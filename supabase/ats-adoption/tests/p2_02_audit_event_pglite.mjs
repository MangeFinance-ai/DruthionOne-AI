/* global process, console, URL */
// P2-02 — PGlite run of mfin_p2_02_audit_event_PROPOSED.sql and its rollback.
//
// Audit finding (2026-10-29 continuation): mfin.audit_event is the foundational business audit
// trail every later phase (P6 batch sign-off, P7B reconciliation submit/approve) is documented as
// writing to — and it had NO local test anywhere. This closes that gap.
//
// Scope note: this proves (a) the preflight/table/grants/function shape exactly as documented,
// (b) fn_mfin_log_audit_event's own logic (org/actor stamped correctly, raises with no caller
// org), and (c) that RLS is enabled with exactly the three documented policies. It does NOT
// simulate `SET ROLE authenticated` to prove row-level enforcement end-to-end under RLS -- no
// existing test in this repository does that either (not even for the already-similar
// bank_reconciliation_event table); that remains an acknowledged gap beyond this pass's scope,
// not something this test silently claims to cover.
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/p2_02_audit_event_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const PROPOSED = A + 'mfin_p2_02_audit_event_PROPOSED.sql'
const ROLLBACK = A + 'rollbacks/mfin_p2_02_audit_event_PROPOSED_rollback.sql'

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

await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema auth; create schema mfin;

create function admin.fn_caller_organization_id() returns bigint
language sql stable as $$ select nullif(current_setting('test.caller_org', true), '')::bigint $$;

create function admin.fn_session_must_change_password() returns boolean
language sql stable as $$ select coalesce(current_setting('test.must_change_password', true), 'false')::boolean $$;

create function auth.uid() returns uuid
language sql stable as $$ select nullif(current_setting('test.caller_uid', true), '')::uuid $$;
`)

// ============================================================================
// Apply the PROPOSED file.
// ============================================================================
try {
  await db.exec(fs.readFileSync(PROPOSED, 'utf8'))
  console.log('✔ PROPOSED applied')
} catch (e) {
  failed++
  console.log('✘ PROPOSED FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}

// ============================================================================
// Preflight: refuses a second application.
// ============================================================================
await expectThrows('preflight refuses to apply a second time (table already exists)',
  () => db.exec(fs.readFileSync(PROPOSED, 'utf8')),
  'mfin.audit_event already exists')
await db.exec('rollback').catch(() => {})

// ============================================================================
// Shape: insert-only by grants, not by convention alone.
// ============================================================================
expect('table starts empty', (await q(`select count(*)::int c from mfin.audit_event`))[0].c, 0)

const priv = async (role, action) => (await q(`select has_table_privilege('${role}', 'mfin.audit_event', '${action}') p`))[0].p
expect('authenticated has SELECT on audit_event', await priv('authenticated', 'SELECT'), true)
expect('authenticated has NO direct INSERT on audit_event (write only through the function)', await priv('authenticated', 'INSERT'), false)
expect('authenticated has NO UPDATE on audit_event', await priv('authenticated', 'UPDATE'), false)
expect('authenticated has NO DELETE on audit_event', await priv('authenticated', 'DELETE'), false)
expect('anon has NO SELECT on audit_event', await priv('anon', 'SELECT'), false)
expect('public has NO SELECT on audit_event', await priv('public', 'SELECT'), false)

const fnExec = async (role) => (await q(`select has_function_privilege('${role}', 'mfin.fn_mfin_log_audit_event(text,text,uuid,jsonb)', 'execute') p`))[0].p
expect('authenticated has NO EXECUTE on fn_mfin_log_audit_event (internal helper only)', await fnExec('authenticated'), false)
expect('anon has NO EXECUTE on fn_mfin_log_audit_event', await fnExec('anon'), false)
expect('public has NO EXECUTE on fn_mfin_log_audit_event', await fnExec('public'), false)

// ============================================================================
// RLS is enabled with exactly the three documented policies (shape proof; enforcement under a
// non-owner role is out of scope -- see the file header note above).
// ============================================================================
expect('RLS is enabled on audit_event', (await q(`select relrowsecurity r from pg_class where oid = 'mfin.audit_event'::regclass`))[0].r, true)
expect('exactly the three documented policies exist, by name',
  (await q(`select polname from pg_policy where polrelid = 'mfin.audit_event'::regclass order by polname`)).map((r) => r.polname),
  ['mfin_audit_event_active_organization_only', 'mfin_audit_event_must_change_password_guard', 'mfin_audit_event_select'])

// ============================================================================
// fn_mfin_log_audit_event: its own logic, called the way a later SECURITY DEFINER function would
// (directly, in SQL -- not through a grant check, since SECURITY DEFINER runs as the owner).
// ============================================================================
await db.exec(`select set_config('test.caller_org', '221', false); select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000001', false);`)

await expectThrows('raises when there is no caller organization, rather than logging a row with organization_id = null',
  () => db.exec(`select set_config('test.caller_org', '', false); select mfin.fn_mfin_log_audit_event('BANK_RECON_APPROVED', 'bank_reconciliation', '30000000-0000-0000-0000-000000000001', '{}'::jsonb);`),
  'no caller organization')
expect('the failed call logged nothing', (await q(`select count(*)::int c from mfin.audit_event`))[0].c, 0)

await db.exec(`select set_config('test.caller_org', '221', false);`)
const inserted = (await q(`select mfin.fn_mfin_log_audit_event('BANK_RECON_APPROVED', 'bank_reconciliation', '30000000-0000-0000-0000-000000000001', '{"version":3}'::jsonb) id`))[0].id
expect('fn_mfin_log_audit_event returns the new row id', typeof inserted === 'string' && inserted.length > 0, true)

const row = (await q(`select organization_id, event_type, entity_type, entity_id::text, actor::text, detail from mfin.audit_event where id = '${inserted}'`))[0]
expect('the row stamps the caller\'s organization_id from admin.fn_caller_organization_id()', Number(row.organization_id), 221)
expect('the row stamps the caller\'s actor from auth.uid()', row.actor, 'aaaaaaaa-0000-0000-0000-000000000001')
expect('event_type/entity_type/entity_id/detail are exactly what was passed',
  [row.event_type, row.entity_type, row.entity_id, row.detail], ['BANK_RECON_APPROVED', 'bank_reconciliation', '30000000-0000-0000-0000-000000000001', { version: 3 }])

await db.exec(`select set_config('test.caller_org', '', false);`) // leave no caller-org set, as a fresh session would start

// ============================================================================
// Rollback, then re-apply (idempotent round trip).
// ============================================================================
try {
  await db.exec(fs.readFileSync(ROLLBACK, 'utf8'))
  console.log('✔ ROLLBACK applied')
} catch (e) {
  failed++
  console.log('✘ ROLLBACK FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}
expect('after rollback: mfin.audit_event no longer exists', (await q(`select to_regclass('mfin.audit_event') is not null e`))[0].e, false)

try {
  await db.exec(fs.readFileSync(PROPOSED, 'utf8'))
  console.log('✔ PROPOSED re-applied after rollback')
} catch (e) {
  failed++
  console.log('✘ PROPOSED re-apply FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}
expect('after re-apply: the table is empty again (a fresh start, not a restore of old rows)', (await q(`select count(*)::int c from mfin.audit_event`))[0].c, 0)

console.log(failed ? `${failed} FAILED` : 'ALL PASSED')
process.exit(failed ? 1 : 0)

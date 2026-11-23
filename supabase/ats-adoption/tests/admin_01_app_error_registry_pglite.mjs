/* global process, console, URL */
// admin-01 — PGlite run of admin_01_app_error_registry_PROPOSED.sql and its rollback.
//
// Audit finding (2026-10-29 continuation): this file is the GO-FORWARD replacement for the
// already-LIVE mfin.fn_mfin_raise (per this file's own header: "mfin.business_error ... applied
// by mfin_p2_01, confirmed live 2026-10-23" -- so mfin_p2_01_error_catalogue_PROPOSED.sql, despite
// its filename, must NOT be treated as a draft or edited; it is immutable production state).
// The frontend's own parser (src/features/mfin/ai/services/app-error-codes.ts, and its test file)
// is already written against THIS file's wire format (admin.fn_app_raise: '[CODE] message' in the
// exception message, bare CODE in HINT, 'correlation_id=...' in DETAIL) -- but nothing had ever
// locally proven that admin.fn_app_raise actually PRODUCES that exact shape. That is the gap this
// test closes: an end-to-end proof that what the SQL raises is exactly what the TS parser accepts
// (the same two regexes app-error-codes.ts uses, reproduced here so the DB-side proof doesn't
// require a cross-runtime TS import).
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/admin_01_app_error_registry_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const PROPOSED = A + 'admin_01_app_error_registry_PROPOSED.sql'
const ROLLBACK = A + 'rollbacks/admin_01_app_error_registry_PROPOSED_rollback.sql'

// The exact contract from src/features/mfin/ai/services/app-error-codes.ts.
const CODE = /^[A-Z]+-[0-9]{4}$/
const MESSAGE_PREFIX = /^\[([A-Z]+-[0-9]{4})\]\s*(.*)$/s
const CORRELATION = /correlation_id=([0-9a-f-]{36})/i

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}
const expectThrows = async (label, fn, assertOnError) => {
  try {
    await fn()
    failed++
    console.log('✘', label, 'did not throw')
  } catch (e) {
    try {
      assertOnError(e)
      console.log('✔', label)
    } catch (assertErr) {
      failed++
      console.log('✘', label, assertErr.message)
    }
  }
}

const db = new PGlite()
const q = async (s) => (await db.query(s)).rows

await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema auth;

create table admin.application (application_id bigint primary key generated always as identity, application_code text unique not null);
insert into admin.application (application_code) values ('ROOT'), ('MFIN'), ('WFO'), ('DRUTHI');

create function admin.fn_caller_organization_id() returns bigint
language sql stable as $$ select nullif(current_setting('test.caller_org', true), '')::bigint $$;

create function auth.uid() returns uuid
language sql stable as $$ select nullif(current_setting('test.caller_uid', true), '')::uuid $$;
`)

try {
  await db.exec(fs.readFileSync(PROPOSED, 'utf8'))
  console.log('✔ PROPOSED applied')
} catch (e) {
  failed++
  console.log('✘ PROPOSED FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}

await expectThrows('preflight refuses to apply a second time (registry already exists)',
  () => db.exec(fs.readFileSync(PROPOSED, 'utf8')),
  (e) => { if (!e.message.includes('admin.app_error_code already exists')) throw new Error(`got "${e.message}"`) })
await db.exec('rollback').catch(() => {})

// ============================================================================
// Seed data and prefix guard.
// ============================================================================
expect('seeds at least the documented ROOT-9001 catch-all', (await q(`select count(*)::int c from admin.app_error_code where error_code = 'ROOT-9001'`))[0].c, 1)
expect('seeds MFIN-4002 cross-referencing the (separately tested) P2-04 immutability trigger', (await q(`select user_message from admin.app_error_code where error_code = 'MFIN-4002'`))[0].user_message, 'Posted journals cannot be changed.')

await expectThrows('the prefix-guard trigger refuses a code filed under the wrong application (WFO code under MFIN)',
  () => db.exec(`insert into admin.app_error_code (error_code, application_id, module, user_message)
                 select 'WFO-1234', application_id, 'AUTH', 'x' from admin.application where application_code = 'MFIN'`),
  (e) => { if (!e.message.includes('must start with the linked application')) throw new Error(`got "${e.message}"`) })

await db.exec(`insert into admin.app_error_code (error_code, application_id, module, user_message)
               select 'WFO-1234', application_id, 'AUTH', 'A WFO-owned test code' from admin.application where application_code = 'WFO'`)
expect('the prefix-guard trigger allows a correctly-prefixed code', (await q(`select count(*)::int c from admin.app_error_code where error_code = 'WFO-1234'`))[0].c, 1)

// ============================================================================
// fn_app_raise: the end-to-end wire-format proof against the TS parser's own regexes.
// ============================================================================
await db.exec(`select set_config('test.caller_org', '221', false); select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000001', false);`)

await expectThrows('a known, active code raises a message the TS parser\'s MESSAGE_PREFIX regex matches, with the bare code in HINT and a UUID correlation id in DETAIL',
  () => db.exec(`select admin.fn_app_raise('MFIN-4002', '{"journalId":"j1"}'::jsonb)`),
  (e) => {
    if (e.hint !== 'MFIN-4002') throw new Error(`hint was "${e.hint}", want "MFIN-4002"`)
    if (!CODE.test(e.hint)) throw new Error('hint does not satisfy the parser\'s own CODE regex')
    const m = MESSAGE_PREFIX.exec(e.message)
    if (!m) throw new Error(`message "${e.message}" does not match the parser's MESSAGE_PREFIX regex`)
    if (m[1] !== 'MFIN-4002') throw new Error(`message's embedded code was "${m[1]}", want "MFIN-4002"`)
    if (m[2] !== 'Posted journals cannot be changed.') throw new Error(`message body was "${m[2]}"`)
    if (!CORRELATION.test(e.detail ?? '')) throw new Error(`detail "${e.detail}" does not carry a correlation_id the parser can extract`)
  })

// ⚠️ DEFECT (found during the prior audit pass, FIXED in this pass): fn_app_raise's own doc
// comment used to claim it "logs it to admin.app_error_log ... THEN raises the exception." It
// never could: the INSERT and the RAISE EXCEPTION shared one top-level statement, with no
// autonomous-transaction mechanism (dblink/postgres_fdw are not loadable in this PGlite harness --
// confirmed empirically, `create extension dblink`/`postgres_fdw` both fail with "extension ... is
// not available" -- and neither is used anywhere else in this project, so assuming either is
// enabled in production would be unverified). An uncaught RAISE EXCEPTION unwinds the entire
// top-level statement, rolling back every write it made, including its own insert moments
// earlier -- proven directly below, and proven NOT fixable by a PL/pgSQL
// BEGIN/EXCEPTION/catch-log-reraise either (a savepoint-scoped insert made while handling the
// exception is rolled back too, once the re-raised exception aborts the same outer transaction;
// verified with a standalone experiment, not assumed).
//
// THE FIX: fn_app_raise no longer attempts to log at all (removing dead code that always failed
// is not a behavior change -- the insert never survived regardless). Persistence moved entirely to
// a NEW, separate function, admin.fn_record_app_error_log, granted directly to `authenticated` and
// called by the client in ITS OWN fresh request/transaction after catching the exception this
// function raises, using the same correlation_id. The one accepted trade-off: the rich
// server-side `context` this function used to attempt to log is not recoverable that way (the
// client never receives it over the wire) -- a client-reported row necessarily carries a smaller,
// client-supplied payload instead (tested below). The identical flaw remains in the ALREADY-LIVE
// mfin.fn_mfin_raise (mfin_p2_01, confirmed live 2026-10-23) -- untouched here, per the hard rule
// against editing an applied migration; a parallel, purely-additive companion for that schema is a
// separate proposed file, not a change to the live function itself.
await expectThrows('fn_app_raise still raises the identical wire shape as before (no regression to the existing contract)',
  () => db.exec(`select admin.fn_app_raise('MFIN-4002', '{"journalId":"j1"}'::jsonb)`),
  (e) => { if (e.hint !== 'MFIN-4002') throw new Error(`hint was "${e.hint}"`) })
expect('fn_app_raise itself still writes nothing (by design now, not by accident -- it no longer tries)',
  (await q(`select count(*)::int c from admin.app_error_log`))[0].c, 0)

await expectThrows('the fail-closed ROOT-9001 path also still raises correctly and still writes nothing itself',
  () => db.exec(`select admin.fn_app_raise('MFIN-9999')`),
  (e) => {
    if (e.hint !== 'ROOT-9001') throw new Error(`hint was "${e.hint}"`)
    const m = MESSAGE_PREFIX.exec(e.message)
    if (!m || m[1] !== 'ROOT-9001') throw new Error(`message was "${e.message}"`)
  })
expect('app_error_log is still empty after both raise paths', (await q(`select count(*)::int c from admin.app_error_log`))[0].c, 0)

// ============================================================================
// fn_record_app_error_log — the fix itself. Every call here is a genuinely separate top-level
// db.query/db.exec, exactly modeling two separate PostgREST requests (the failed RPC call, then
// the client's own follow-up log call) -- not one transaction catching its own exception.
// ============================================================================
const CORR_1 = '30000000-0000-0000-0000-000000000001'

await expectThrows('RED, reproduced once more for the record: the raise itself (call #1) persists nothing',
  () => db.exec(`select admin.fn_app_raise('MFIN-4002', '{"journalId":"ignored-by-design"}'::jsonb)`),
  () => {})
expect('still zero rows after call #1 alone', (await q(`select count(*)::int c from admin.app_error_log`))[0].c, 0)

// Call #2: a SEPARATE statement/transaction, as the fix requires. This is the actual proof the
// defect is closed: a row now exists despite call #1's own transaction having aborted.
await db.exec(`select admin.fn_record_app_error_log('${CORR_1}', 'MFIN-4002', '{"screen":"JournalEntriesScreen"}'::jsonb)`)
const row1 = (await q(`select organization_id, error_code, actor::text actor, context from admin.app_error_log where correlation_id = '${CORR_1}'`))[0]
expect('GREEN: the fix persists a row across the transaction boundary the defect could not cross', !!row1, true)
expect('organization_id is server-derived from the caller\'s own session, not client input', row1.organization_id, 221)
expect('actor is server-derived (auth.uid()), not client input', row1.actor, 'aaaaaaaa-0000-0000-0000-000000000001')
expect('error_code is recorded as given (it was validated against the registry first)', row1.error_code, 'MFIN-4002')
expect('context is namespaced as client-reported, with the client payload nested under its own key -- never merged flat with server-trusted fields',
  row1.context, { source: 'client_reported', clientContext: { screen: 'JournalEntriesScreen' } })

const before = (await q(`select count(*)::int c from admin.app_error_log`))[0].c
await db.exec(`select admin.fn_record_app_error_log('${CORR_1}', 'MFIN-4002', '{"screen":"a retried call, different payload"}'::jsonb)`)
expect('idempotent on correlation_id: a retried log call (network retry) does not create a second row',
  (await q(`select count(*)::int c from admin.app_error_log`))[0].c, before)
expect('the retried call\'s different payload did NOT overwrite the original row (on conflict do nothing, not do update)',
  (await q(`select context from admin.app_error_log where correlation_id = '${CORR_1}'`))[0].context,
  { source: 'client_reported', clientContext: { screen: 'JournalEntriesScreen' } })

const before2 = (await q(`select count(*)::int c from admin.app_error_log`))[0].c
await db.exec(`select admin.fn_record_app_error_log('30000000-0000-0000-0000-000000000099', 'NOT-A-REAL-CODE', '{}'::jsonb)`)
expect('an unregistered error_code is a silent no-op -- it never raises (a logging call must never mask the original error)',
  (await q(`select count(*)::int c from admin.app_error_log`))[0].c, before2)

const before3 = (await q(`select count(*)::int c from admin.app_error_log`))[0].c
await db.exec(`select admin.fn_record_app_error_log(null, 'MFIN-4002', '{}'::jsonb)`)
await db.exec(`select admin.fn_record_app_error_log('30000000-0000-0000-0000-000000000098', null, '{}'::jsonb)`)
expect('null correlation_id or null error_code is also a silent no-op, never an exception',
  (await q(`select count(*)::int c from admin.app_error_log`))[0].c, before3)

// ============================================================================
// Backend-only: deny-all RLS plus revoked grants are two independent locks. The one exception is
// fn_record_app_error_log itself, which the client MUST be able to call.
// ============================================================================
expect('RLS is enabled on app_error_code', (await q(`select relrowsecurity r from pg_class where oid = 'admin.app_error_code'::regclass`))[0].r, true)
expect('RLS is enabled on app_error_log', (await q(`select relrowsecurity r from pg_class where oid = 'admin.app_error_log'::regclass`))[0].r, true)
expect('NO policy exists on app_error_code (deny-all by RLS alone, not by a policy that could be loosened)',
  (await q(`select count(*)::int c from pg_policy where polrelid = 'admin.app_error_code'::regclass`))[0].c, 0)
expect('NO policy exists on app_error_log', (await q(`select count(*)::int c from pg_policy where polrelid = 'admin.app_error_log'::regclass`))[0].c, 0)

const priv = async (role, rel, action) => (await q(`select has_table_privilege('${role}', '${rel}', '${action}') p`))[0].p
expect('authenticated has NO SELECT on app_error_code (second, independent lock)', await priv('authenticated', 'admin.app_error_code', 'SELECT'), false)
expect('authenticated has NO SELECT on app_error_log', await priv('authenticated', 'admin.app_error_log', 'SELECT'), false)
const fnExec = async (role, sig) => (await q(`select has_function_privilege('${role}', 'admin.${sig}', 'execute') p`))[0].p
expect('authenticated has NO EXECUTE on fn_app_raise (internal helper only)', await fnExec('authenticated', 'fn_app_raise(text,jsonb)'), false)
expect('authenticated HAS EXECUTE on fn_record_app_error_log (this one IS client-callable, by design)',
  await fnExec('authenticated', 'fn_record_app_error_log(uuid,text,jsonb)'), true)
expect('public does NOT have EXECUTE on fn_record_app_error_log', await fnExec('public', 'fn_record_app_error_log(uuid,text,jsonb)'), false)
expect('anon does NOT have EXECUTE on fn_record_app_error_log', await fnExec('anon', 'fn_record_app_error_log(uuid,text,jsonb)'), false)

// ============================================================================
// Rollback, then re-apply (idempotent round trip).
// ============================================================================
await db.exec(`select set_config('test.caller_org', '', false);`)
try {
  await db.exec(fs.readFileSync(ROLLBACK, 'utf8'))
  console.log('✔ ROLLBACK applied')
} catch (e) {
  failed++
  console.log('✘ ROLLBACK FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}
expect('after rollback: admin.app_error_code no longer exists', (await q(`select to_regclass('admin.app_error_code') is not null e`))[0].e, false)
expect('after rollback: fn_record_app_error_log no longer exists either', (await q(`select to_regprocedure('admin.fn_record_app_error_log(uuid,text,jsonb)') is not null e`))[0].e, false)

try {
  await db.exec(fs.readFileSync(PROPOSED, 'utf8'))
  console.log('✔ PROPOSED re-applied after rollback')
} catch (e) {
  failed++
  console.log('✘ PROPOSED re-apply FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}
expect('after re-apply: the seed rows are back (a fresh seed, not a restore)', (await q(`select count(*)::int c from admin.app_error_code where error_code = 'ROOT-9001'`))[0].c, 1)

await db.exec(`select set_config('test.caller_org', '221', false); select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000001', false);`)
const CORR_2 = '30000000-0000-0000-0000-000000000002'
await db.exec(`select admin.fn_record_app_error_log('${CORR_2}', 'MFIN-4002', '{}'::jsonb)`)
expect('after re-apply: the fix still works end to end', (await q(`select count(*)::int c from admin.app_error_log where correlation_id = '${CORR_2}'`))[0].c, 1)

console.log(failed ? `${failed} FAILED` : 'ALL PASSED')
process.exit(failed ? 1 : 0)

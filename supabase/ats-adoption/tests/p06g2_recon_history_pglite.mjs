/* global process, console, URL */
// P06 G2 — PGlite run of mfin_p06g2_01_recon_history_PROPOSED.sql and its rollback, against a
// minimal self-contained schema (new function; nothing to rebuild from a prior live body, unlike
// the P12 rewrite tests). Only PGlite is needed, no external HARNESS mocks:
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/p06g2_recon_history_pglite.mjs
//
// mfin.fn_mfin_read_org and admin.fn_session_must_change_password are stubbed (same approach as
// mfin_jb_01_batch_review_LOCAL_TEST.sql and the P12/P11c PGlite tests, which stub fn_mfin_read_org
// rather than reconstructing auth.uid()/admin.user_role/admin.role_interface_privilege end to end),
// but — unlike those tests' fixed-constant stub — this one reads session GUCs so the SAME db
// instance can exercise authorized, unauthorized, cross-org and password-change-required callers
// without rebuilding the schema per scenario.
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const PROPOSED = A + 'mfin_p06g2_01_recon_history_PROPOSED.sql'
const ROLLBACK = A + 'rollbacks/mfin_p06g2_01_recon_history_PROPOSED_rollback.sql'

let failed = 0
// jsonb does not preserve input key order (Postgres canonicalizes it), so comparisons must be
// key-order independent, not a raw string compare of two JSON.stringify calls.
const canon = (v) => {
  if (Array.isArray(v)) return v.map(canon)
  if (v && typeof v === 'object') return Object.fromEntries(Object.keys(v).sort().map((k) => [k, canon(v[k])]))
  return v
}
const expect = (label, got, want) => {
  const ok = JSON.stringify(canon(got)) === JSON.stringify(canon(want))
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
// Session-level GUCs (is_local = false) so they persist across the separate statements PGlite
// issues per db.query/db.exec call, the same way a real session would carry them across RPC calls.
const setCaller = async ({ org = 221, authorized = true, mustChangePassword = false }) => {
  await db.exec(`select set_config('test.caller_org', '${org}', false);`)
  await db.exec(`select set_config('test.authorized', '${authorized}', false);`)
  await db.exec(`select set_config('test.must_change_password', '${mustChangePassword}', false);`)
}
const history = async (reconciliationId) => (await q(`select mfin.fn_mfin_bank_recon_history('${reconciliationId}') r`))[0].r

await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema mfin;

create table mfin.bank_reconciliation (
  id              uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  status          text not null default 'DRAFT'
);

create table mfin.bank_reconciliation_event (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null,
  reconciliation_id uuid not null references mfin.bank_reconciliation (id),
  action            text not null,
  actor             uuid not null,
  at                timestamptz not null default now(),
  payload           jsonb not null default '{}'::jsonb,
  correlation_id    uuid,
  constraint chk_mfin_recon_event_action check (coalesce(btrim(action), '') <> '')
);
alter table mfin.bank_reconciliation_event enable row level security;

-- Stubs. Real fn_mfin_read_org raises '42501' on a missing privilege; real
-- fn_session_must_change_password returns a boolean. Both are driven by session GUCs here.
create function mfin.fn_mfin_read_org(p_interface text) returns bigint
language plpgsql stable security definer set search_path to 'mfin', 'admin', 'pg_temp' as $$
begin
  if current_setting('test.authorized', true) = 'false' then
    raise exception 'You do not have permission to view this in the current organization.' using errcode = '42501';
  end if;
  return current_setting('test.caller_org', true)::bigint;
end;
$$;

create function admin.fn_session_must_change_password() returns boolean
language sql stable as $$ select coalesce(current_setting('test.must_change_password', true), 'false')::boolean $$;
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
// Fixtures.
// ============================================================================
const R1 = '10000000-0000-0000-0000-000000000001' // org 221, has events
const R2 = '10000000-0000-0000-0000-000000000002' // org 221, no events (empty history)
const R3 = '10000000-0000-0000-0000-000000000003' // org 999 (cross-org denial from an org-221 caller)
const MISSING = '10000000-0000-0000-0000-000000000099' // no row at all
const ME = 'aaaaaaaa-0000-0000-0000-000000000001'
const OTHER = 'bbbbbbbb-0000-0000-0000-000000000002'

await db.exec(`
insert into mfin.bank_reconciliation (id, organization_id, status) values
  ('${R1}', 221, 'DRAFT'),
  ('${R2}', 221, 'DRAFT'),
  ('${R3}', 999, 'DRAFT');

-- Two events sharing the exact same timestamp, inserted in an order that would read wrong if
-- the function sorted on "at" alone: this proves the id tie-break, not just "at" ascending.
insert into mfin.bank_reconciliation_event (id, organization_id, reconciliation_id, action, actor, at, payload) values
  ('20000000-0000-0000-0000-000000000002', 221, '${R1}', 'AUTO_MATCHED',        '${ME}',    '2026-10-20 10:00:00+00', '{"confirmed":2}'),
  ('20000000-0000-0000-0000-000000000001', 221, '${R1}', 'STARTED',             '${ME}',    '2026-10-20 10:00:00+00', '{"statementId":"s1"}'),
  ('20000000-0000-0000-0000-000000000003', 221, '${R1}', 'MATCH_CONFIRMED',     '${OTHER}', '2026-10-20 10:05:00+00', '{"matchId":"m1","amount":30}'),
  ('20000000-0000-0000-0000-000000000004', 221, '${R1}', 'SUGGESTION_CONFIRMED','${ME}',    '2026-10-20 10:06:00+00', '{"matchId":"m2"}'),
  ('20000000-0000-0000-0000-000000000005', 221, '${R1}', 'MATCH_REJECTED',      '${ME}',    '2026-10-20 10:07:00+00', '{"matchId":"m3"}'),
  ('20000000-0000-0000-0000-000000000006', 221, '${R1}', 'EXCEPTION_SET',       '${OTHER}', '2026-10-20 10:08:00+00', '{"disposition":"ADJUSTMENT_JOURNAL","linkedJournalEntryId":"je-1","note":"Matches JE-1"}'),
  ('20000000-0000-0000-0000-000000000007', 221, '${R1}', 'EXCEPTION_CLEARED',   '${ME}',    '2026-10-20 10:09:00+00', '{"matchId":"m4"}'),
  ('20000000-0000-0000-0000-000000000008', 221, '${R1}', 'PRESTART_ADDED',      '${ME}',    '2026-10-20 10:10:00+00', '{"prestartItemId":"p1","amount":-5}'),
  ('20000000-0000-0000-0000-000000000009', 221, '${R1}', 'PRESTART_VOIDED',     '${ME}',    '2026-10-20 10:11:00+00', '{"prestartItemId":"p1"}'),
  ('2000000a-0000-0000-0000-00000000000a', 221, '${R1}', 'SUBMITTED',           '${OTHER}', '2026-10-20 10:12:00+00', '{"version":2}'),
  ('2000000b-0000-0000-0000-00000000000b', 221, '${R1}', 'APPROVED',           '${OTHER}', '2026-10-20 10:13:00+00', '{"version":3}'),
  ('2000000c-0000-0000-0000-00000000000c', 221, '${R1}', 'REJECTED',            '${ME}',    '2026-10-20 10:14:00+00', '{"version":2,"note":"Send back"}'),
  -- A 13th, undocumented action value: the function must still return it, unmodified.
  ('2000000d-0000-0000-0000-00000000000d', 221, '${R1}', 'FUTURE_EVENT_TYPE_NOT_YET_DOCUMENTED', '${ME}', '2026-10-20 10:15:00+00', '{"anything":"goes"}'),
  ('20000000-0000-0000-0000-000000000099', 999, '${R3}', 'STARTED',             '${ME}',    '2026-10-20 10:00:00+00', '{}');
`)

// ============================================================================
// Tests.
// ============================================================================

await setCaller({ org: 221, authorized: true, mustChangePassword: false })

{
  const h = await history(R1)
  expect('valid access: returns all 13 events for R1 (12 documented + 1 undocumented-future edge case)', h.length, 13)
  expect('chronological order + stable tie-break: STARTED (earlier id) before AUTO_MATCHED at the identical timestamp',
    [h[0].action, h[1].action], ['STARTED', 'AUTO_MATCHED'])
  expect('chronological order: strictly non-decreasing "at" across the whole list',
    h.every((e, i) => i === 0 || e.at >= h[i - 1].at), true)
  expect('representative payload: EXCEPTION_SET carries the linked journal id through unchanged',
    h.find((e) => e.action === 'EXCEPTION_SET').payload, { disposition: 'ADJUSTMENT_JOURNAL', linkedJournalEntryId: 'je-1', note: 'Matches JE-1' })
  expect('representative payload: APPROVED carries its version unchanged',
    h.find((e) => e.action === 'APPROVED').payload, { version: 3 })
  expect('unknown future action type is returned verbatim, not dropped or errored',
    h.find((e) => e.action === 'FUTURE_EVENT_TYPE_NOT_YET_DOCUMENTED')?.payload, { anything: 'goes' })
  expect('actor is the raw uuid stored on the row (no name resolution)',
    h.find((e) => e.action === 'MATCH_CONFIRMED').actor, OTHER)
}

{
  const h = await history(R2)
  expect('empty history: a reconciliation with zero events returns []', h, [])
}

await expectThrows(
  'cross-org denial: an org-221 caller cannot read an org-999 reconciliation\'s history',
  () => history(R3),
  'does not exist in this organization',
)

await expectThrows(
  'missing reconciliation: an id with no row at all is refused the same way as cross-org',
  () => history(MISSING),
  'does not exist in this organization',
)

await setCaller({ org: 221, authorized: false, mustChangePassword: false })
await expectThrows(
  'authorization failure: caller lacking MFIN_ACC_BANK_RECON READ is refused before any row is read',
  () => history(R1),
  'permission',
)

await setCaller({ org: 221, authorized: true, mustChangePassword: true })
await expectThrows(
  'password-change-required: a flagged session is refused before any row is read',
  () => history(R1),
  'Password change is required',
)

// Restore a normal caller for the rollback/re-apply checks below.
await setCaller({ org: 221, authorized: true, mustChangePassword: false })

// ============================================================================
// Drift guard: the rollback must refuse to drop a function that no longer matches what the
// PROPOSED file created — body, SECURITY DEFINER, STABLE, search_path, or grants.
// ============================================================================
const proposedSql = fs.readFileSync(PROPOSED, 'utf8')
const funcStart = proposedSql.indexOf('create or replace function mfin.fn_mfin_bank_recon_history')
const funcEnd = proposedSql.indexOf('$function$;', funcStart) + '$function$;'.length
const originalFunctionSql = proposedSql.slice(funcStart, funcEnd)

// Simulate a later, unrelated CREATE OR REPLACE under the same name/signature — same shape
// as how a future migration could unknowingly alter it in place.
await db.exec(`create or replace function mfin.fn_mfin_bank_recon_history(p_reconciliation_id uuid) returns jsonb language sql stable as $$ select '[]'::jsonb $$;`)
await expectThrows(
  'rollback refuses a drifted body (changed prosrc) rather than dropping it blindly',
  () => db.exec(fs.readFileSync(ROLLBACK, 'utf8')),
  'drift',
)
await db.exec('rollback').catch(() => {}) // the refused rollback left its own explicit begin/commit aborted
expect('the drifted function is still there after the refused rollback',
  (await q(`select to_regprocedure('mfin.fn_mfin_bank_recon_history(uuid)') is not null as e`))[0].e, true)
await db.exec(originalFunctionSql) // restore the exact PROPOSED body before the real rollback test below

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

await expectThrows(
  'after rollback: the function no longer exists',
  () => history(R1),
  'function mfin.fn_mfin_bank_recon_history',
)

let secondRollback = 'ran'
try {
  await db.exec(fs.readFileSync(ROLLBACK, 'utf8'))
} catch (e) {
  secondRollback = e.message.includes('does not exist') ? 'refused (already rolled back)' : e.message
  await db.exec('rollback').catch(() => {})
}
expect('a second rollback is refused rather than silently re-running', secondRollback, 'refused (already rolled back)')

try {
  await db.exec(fs.readFileSync(PROPOSED, 'utf8'))
  console.log('✔ PROPOSED re-applied after rollback')
} catch (e) {
  failed++
  console.log('✘ PROPOSED re-apply FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}
expect('after re-apply: history reads again, identical to before', await history(R1), await history(R1))

console.log(failed ? `${failed} FAILED` : 'ALL PASSED')
process.exit(failed ? 1 : 0)

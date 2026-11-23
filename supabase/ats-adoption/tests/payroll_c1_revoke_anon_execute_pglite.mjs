/* global process, console, URL */
// Local PGlite test for payroll_c1_revoke_anon_execute_REVIEW.sql (and its rollback), against stand-in functions with the
// live signatures and live-like default grants (PUBLIC, anon and authenticated can execute). NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/payroll_c1_revoke_anon_execute_pglite.mjs
// The stand-in bodies differ from live, so the test swaps the audited md5 values in the file for the stand-ins' own md5 values.
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD_RAW = fs.readFileSync(A + 'payroll_c1_revoke_anon_execute_REVIEW.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/payroll_c1_revoke_anon_execute_REVIEW_rollback.sql', 'utf8')
const VERIFY = fs.readFileSync(A + 'payroll_c1_revoke_anon_execute_VERIFY.sql', 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }

const FNS = [
  ['mfin.fn_mfin_bank_account_reveal(uuid)', 'aa2ab9ea216358abaf8952746a25ec4f', 'create function mfin.fn_mfin_bank_account_reveal(p_id uuid) returns jsonb language sql security definer as $$ select \'{}\'::jsonb $$'],
  ['mfin.fn_mfin_bank_account_save(jsonb, uuid)', '9c1e3ee4ee4cd3965ac90d4fd92fc147', 'create function mfin.fn_mfin_bank_account_save(p_payload jsonb, p_id uuid) returns jsonb language sql security definer as $$ select p_payload $$'],
  ['mfin.fn_mfin_bank_account_set_status(uuid, text, text)', '6f681916c3e83f2aba36021e4d4ccbb3', 'create function mfin.fn_mfin_bank_account_set_status(p_id uuid, p_status text, p_reason text) returns jsonb language sql security definer as $$ select \'{"s":1}\'::jsonb $$'],
  ['mfin.fn_mfin_import_bank_accounts(text, jsonb, boolean)', '4de16b2b4c6a6b4a9e6a04a75a73e3df', 'create function mfin.fn_mfin_import_bank_accounts(p_file_name text, p_rows jsonb, p_dry_run boolean) returns jsonb language sql security definer as $$ select p_rows $$'],
  ['wfo.fn_my_leave_dashboard()', '8d773657f6cae2764094b888135fbc18', 'create function wfo.fn_my_leave_dashboard() returns jsonb language sql security definer as $$ select \'[]\'::jsonb $$'],
  ['wfo.fn_decide_timesheet(uuid, text, text)', '1a889b3d18abdd8055211a98a184ad54', 'create function wfo.fn_decide_timesheet(p_timesheet_id uuid, p_decision text, p_note text) returns void language sql security definer as $$ select $$'],
]

async function fresh () {
  const db = new PGlite()
  await db.exec('create role authenticated; create role anon; create schema mfin; create schema wfo;')
  for (const [sig, , ddl] of FNS) {
    await db.exec(ddl)
    // Live state: an explicit anon/authenticated grant on top of PUBLIC's default EXECUTE.
    await db.exec(`grant execute on function ${sig} to anon, authenticated;`)
  }
  return db
}
const run = async (db, sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const md5s = async (db) => Object.fromEntries((await db.query(`select p.oid::regprocedure::text as f, md5(p.prosrc) as m from pg_proc p join pg_namespace n on n.oid = p.pronamespace where n.nspname in ('mfin','wfo')`)).rows.map((r) => [r.f, r.m]))
const withStandInMd5 = async (db, sql) => { const live = await md5s(db); let s = sql; for (const [sig, audited] of FNS) s = s.replaceAll(audited, live[sig.replace(/, /g, ',')] ?? live[sig]); return s }
const priv = async (db, role, sig) => (await db.query(`select has_function_privilege('${role}', '${sig}', 'EXECUTE') as p`)).rows[0].p
const publicExec = async (db, sig) => (await db.query(`select coalesce((select bool_or(e.grantee = 0) from pg_proc p, aclexplode(p.proacl) e where p.oid = to_regprocedure('${sig}') and e.privilege_type = 'EXECUTE'), (select p.proacl is null from pg_proc p where p.oid = to_regprocedure('${sig}'))) as p`)).rows[0].p

// 1. Before: everyone can execute.
let db = await fresh()
for (const [sig] of FNS) expect(`before: anon can execute ${sig}`, await priv(db, 'anon', sig), true)

// 2. Drift: the audited md5 values do not match the stand-ins, so the file refuses and changes nothing.
const drift = await run(db, FORWARD_RAW)
expect('drift: refused with PAYROLL_C1_GRANTS_DRIFT', /PAYROLL_C1_GRANTS_DRIFT/.test(drift || ''), true)
expect('drift: anon still has EXECUTE (nothing changed)', await priv(db, 'anon', FNS[0][0]), true)

// 3. Apply with matching md5 values.
const FORWARD = await withStandInMd5(db, FORWARD_RAW)
expect('apply: no error', await run(db, FORWARD), null)
for (const [sig] of FNS) {
  expect(`after: anon cannot execute ${sig}`, await priv(db, 'anon', sig), false)
  expect(`after: PUBLIC cannot execute ${sig}`, await publicExec(db, sig), false)
}
for (const [sig] of FNS.slice(0, 5)) expect(`after: signed-in users keep ${sig}`, await priv(db, 'authenticated', sig), true)
expect('after: signed-in users cannot execute fn_decide_timesheet (Section B)', await priv(db, 'authenticated', FNS[5][0]), false)

// 4. VERIFY reads cleanly.
const v = (await db.query(await withStandInMd5(db, VERIFY))).rows
expect('verify: 6 rows', v.length, 6)
expect('verify: md5_unchanged true everywhere', v.every((r) => r.md5_unchanged), true)
expect('verify: body printed for fn_decide_timesheet only', v.filter((r) => r.body_for_review).length, 1)

// 5. Second run is harmless (grants are idempotent).
expect('re-run: no error', await run(db, FORWARD), null)

// 6. Rollback restores PUBLIC, anon and authenticated.
expect('rollback: no error', await run(db, ROLLBACK), null)
for (const [sig] of FNS) {
  expect(`rollback: anon can execute ${sig} again`, await priv(db, 'anon', sig), true)
  expect(`rollback: PUBLIC can execute ${sig} again`, await publicExec(db, sig), true)
  expect(`rollback: signed-in users can execute ${sig}`, await priv(db, 'authenticated', sig), true)
}

// 7. The commented alternative for Section B: signed-in users keep fn_decide_timesheet, anon and PUBLIC lose it.
db = await fresh()
const alt = (await withStandInMd5(db, FORWARD_RAW))
  .replace('revoke all on function wfo.fn_decide_timesheet(uuid, text, text) from public, anon, authenticated;\n', '')
  .replace('-- revoke all on function wfo.fn_decide_timesheet(uuid, text, text) from public, anon;', 'revoke all on function wfo.fn_decide_timesheet(uuid, text, text) from public, anon;')
  .replace('-- grant execute on function wfo.fn_decide_timesheet(uuid, text, text) to authenticated;', 'grant execute on function wfo.fn_decide_timesheet(uuid, text, text) to authenticated;')
expect('alternative Section B: no error', await run(db, alt), null)
expect('alternative Section B: signed-in users keep fn_decide_timesheet', await priv(db, 'authenticated', FNS[5][0]), true)
expect('alternative Section B: anon cannot execute it', await priv(db, 'anon', FNS[5][0]), false)

// 8. A missing function refuses and changes nothing.
db = await fresh()
const fwd = await withStandInMd5(db, FORWARD_RAW)
await db.exec('drop function wfo.fn_my_leave_dashboard()')
expect('missing function: refused', /does not exist/.test((await run(db, fwd)) || ''), true)
expect('missing function: anon still has the bank reveal function', await priv(db, 'anon', FNS[0][0]), true)

console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

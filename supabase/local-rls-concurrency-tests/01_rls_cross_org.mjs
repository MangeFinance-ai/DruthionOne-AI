#!/usr/bin/env node
/* global process, console */
// C12 RLS cross-org scenario (plan section 4): org 999 must not be able to read or write
// org 221's bank_reconciliation_prestart_item row through RLS, authenticated as a real
// non-superuser session with real JWT claims -- not through a SECURITY DEFINER function,
// and not bypassed by a superuser connection.
//
// ⚠️ UNVERIFIED. Requires `supabase start` (or an equivalent local Postgres with the real
// migrations applied) and the `pg` npm package (not currently a project dependency --
// see README.md). Run supabase/local-rls-concurrency-tests/seed.sql first.
//
//   node supabase/local-rls-concurrency-tests/01_rls_cross_org.mjs

import { assertLocalOnly, readLocalConnectionConfig } from './lib/local-db-guard.mjs'

const config = readLocalConnectionConfig()
assertLocalOnly(config)

// `pg` is intentionally not a declared dependency yet (see README.md) -- fail with a clear
// message rather than a bare "Cannot find module" if it has not been installed.
let Client
try {
  ;({ Client } = await import('pg'))
} catch {
  console.error('The "pg" package is required and is not installed. See supabase/local-rls-concurrency-tests/README.md.')
  process.exit(1)
}

const ORG_221_PRESTART_ITEM_ID = '99990000-0000-0000-0000-00000000aaaa'
const ORG_999_USER = '99999999-9999-9999-9999-999999999999'
const ORG_221_USER = '11111111-1111-1111-1111-111111111221'

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}

// Opens one session as the given auth user, with real `request.jwt.claims` the way
// PostgREST sets them -- not a superuser connection, not a SECURITY DEFINER bypass.
async function asUser(authUserId, fn) {
  const client = new Client(config)
  await client.connect()
  try {
    await client.query('begin')
    await client.query(`set local role authenticated`)
    await client.query(`select set_config('request.jwt.claims', $1, true)`, [
      JSON.stringify({ sub: authUserId, role: 'authenticated' }),
    ])
    return await fn(client)
  } finally {
    await client.query('rollback').catch(() => {})
    await client.end()
  }
}

// --- org 999 (the outsider) ---
await asUser(ORG_999_USER, async (client) => {
  const read = await client.query('select 1 from mfin.bank_reconciliation_prestart_item where id = $1', [ORG_221_PRESTART_ITEM_ID])
  expect('org 999 cannot read org 221\'s pre-start item (RLS filters it to zero rows, not an error)', read.rowCount, 0)

  let writeBlocked = false
  let writeRowCount = null
  try {
    const write = await client.query(
      "update mfin.bank_reconciliation_prestart_item set note = 'tampered by org 999' where id = $1",
      [ORG_221_PRESTART_ITEM_ID]
    )
    writeRowCount = write.rowCount
  } catch {
    writeBlocked = true
  }
  expect('org 999 cannot write org 221\'s pre-start item (either 0 rows affected or a policy violation)',
    writeBlocked || writeRowCount === 0, true)
})

// --- org 221 (the legitimate owner) ---
await asUser(ORG_221_USER, async (client) => {
  const read = await client.query('select note from mfin.bank_reconciliation_prestart_item where id = $1', [ORG_221_PRESTART_ITEM_ID])
  expect('org 221 CAN read its own pre-start item (RLS does not over-block the legitimate tenant)', read.rowCount, 1)
})

console.log(failed === 0 ? '\nAll checks passed.' : `\n${failed} check(s) FAILED.`)
process.exit(failed === 0 ? 0 : 1)

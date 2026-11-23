#!/usr/bin/env node
/* global process, console */
// C12 concurrency scenario (plan section 3, adapted to submit): two concurrent sessions
// both call fn_mfin_bank_recon_submit on the SAME DRAFT reconciliation, both having loaded
// the same version number before racing. fn_mfin_bank_recon_lock's `select ... for update`
// plus its `p_expected_version` check (errcode 40001) should let exactly one through and
// make the other fail with the version-mismatch error, not silently interleave or double-apply.
//
// ⚠️ UNVERIFIED. Requires `supabase start` and the `pg` npm package (see README.md). Run
// supabase/local-rls-concurrency-tests/seed.sql first, from a FRESH local stack (this
// script submits the seeded reconciliation; re-running it against an already-SUBMITTED
// one will not reproduce the race -- reset and reseed between runs).
//
//   node supabase/local-rls-concurrency-tests/02_concurrent_submit_version_race.mjs

import { assertLocalOnly, readLocalConnectionConfig } from './lib/local-db-guard.mjs'

const config = readLocalConnectionConfig()
assertLocalOnly(config)

let Client
try {
  ;({ Client } = await import('pg'))
} catch {
  console.error('The "pg" package is required and is not installed. See supabase/local-rls-concurrency-tests/README.md.')
  process.exit(1)
}

const RECON_ID = '99990000-0000-0000-0000-000000000099'
const LINE_ID = '99990000-0000-0000-0000-000000000011'
const USER_A = '11111111-1111-1111-1111-111111111221'
const USER_B = '11111111-1111-1111-1111-111111111222'

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}

async function clientAsUser(authUserId) {
  const client = new Client(config)
  await client.connect()
  await client.query('set role authenticated')
  await client.query(`select set_config('request.jwt.claims', $1, false)`, [
    JSON.stringify({ sub: authUserId, role: 'authenticated' }),
  ])
  return client
}

const setup = await clientAsUser(USER_A)
try {
  // Clear the one business-rule gate unrelated to what this script tests (RCN-006,
  // "lines unexplained") BEFORE the race, as a single, non-raced call: document the
  // seeded bank line as an exception so the reconciliation balances and submit's only
  // remaining failure mode is the version check this script is actually probing.
  await setup.query('select mfin.fn_mfin_bank_recon_set_exception($1, $2, $3, $4)', [
    RECON_ID, LINE_ID, 'UNIDENTIFIED', 'RLS/concurrency test fixture: deliberately left unmatched, documented so submit balances',
  ])

  const { rows: [{ version: expectedVersion }] } = await setup.query(
    'select version from mfin.bank_reconciliation where id = $1', [RECON_ID]
  )
  console.log(`Both sessions will race fn_mfin_bank_recon_submit with expected_version = ${expectedVersion}`)

  const clientA = await clientAsUser(USER_A)
  const clientB = await clientAsUser(USER_B)
  try {
    const results = await Promise.allSettled([
      clientA.query('select mfin.fn_mfin_bank_recon_submit($1, $2) r', [RECON_ID, expectedVersion]),
      clientB.query('select mfin.fn_mfin_bank_recon_submit($1, $2) r', [RECON_ID, expectedVersion]),
    ])

    const fulfilled = results.filter((r) => r.status === 'fulfilled')
    const rejected = results.filter((r) => r.status === 'rejected')

    expect('exactly one of the two concurrent submits succeeds', fulfilled.length, 1)
    expect('exactly one of the two concurrent submits is rejected', rejected.length, 1)

    if (rejected.length === 1) {
      const message = String(rejected[0].reason?.message ?? '')
      const code = rejected[0].reason?.code
      expect('the rejected submit fails with the version-mismatch error (errcode 40001), not a different error',
        code === '40001' || /changed since you loaded it/i.test(message), true)
    }

    if (fulfilled.length === 1) {
      const row = fulfilled[0].value.rows[0].r
      expect('the successful submit reports status SUBMITTED', row.status, 'SUBMITTED')
    }

    // Final state: exactly one SUBMITTED, never a lost update or a double-apply.
    const { rows: [final] } = await setup.query('select status, version from mfin.bank_reconciliation where id = $1', [RECON_ID])
    expect('final reconciliation status is SUBMITTED', final.status, 'SUBMITTED')
    expect('version advanced by exactly 1 from the raced read (no double-apply)', final.version, expectedVersion + 1)
  } finally {
    await clientA.end()
    await clientB.end()
  }
} finally {
  await setup.end()
}

console.log(failed === 0 ? '\nAll checks passed.' : `\n${failed} check(s) FAILED.`)
process.exit(failed === 0 ? 0 : 1)

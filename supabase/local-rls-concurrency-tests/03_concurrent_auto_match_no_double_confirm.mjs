#!/usr/bin/env node
/* global process, console */
// C12 concurrency scenario (plan section 3, auto_match variant): two concurrent sessions
// both call fn_mfin_bank_recon_auto_match on the SAME DRAFT reconciliation. The function's
// own pg_advisory_xact_lock (keyed on bank_account_id) should serialize them; this script
// proves that end to end by checking the RESULT, not just the absence of an error: after
// both calls settle, the GL line must be CONFIRMED by exactly one match row, never two
// (the exact anomaly `uq_mfin_recon_match_gl_line_confirmed` exists to prevent at the
// constraint level -- this checks the application behaves correctly, not just that the
// constraint would catch it if it didn't).
//
// ⚠️ UNVERIFIED. Requires `supabase start` and the `pg` npm package (see README.md). Run
// supabase/local-rls-concurrency-tests/seed.sql first. This script posts its own GL-side
// journal entry (see the comment above GL_POSTING below) because doing so needs an OPEN
// accounting period and the real `fn_mfin_write_journal` signature, which seed.sql
// deliberately does not guess at — if that call fails here, the function's signature has
// likely moved; check `supabase/migrations/20261013190000_mfin_ledger_function_audit_hardening.sql`
// for the live one and fix GL_POSTING below before re-running.
//
//   node supabase/local-rls-concurrency-tests/03_concurrent_auto_match_no_double_confirm.mjs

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

const RECON_ID = '99990000-0000-0000-0000-00000000a2aa' // see seed.sql's second reconciliation, account 101/statement 102/line 111
const BANK_ACCOUNT_ID = '99990000-0000-0000-0000-000000000101'
const LINE_DATE = '2026-01-15'
const LINE_AMOUNT = 100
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
  // --- GL_POSTING: post a journal matching the bank line (same date, same amount) so
  // auto_match's rule R2 (same date, HIGH confidence) has a real pair to confirm. Signature
  // per docs/mfin-playbook (C16_DRIFT.md #13): fn_mfin_write_journal(organization_id bigint,
  // accounting_book_id uuid, posting_date date, reference text, description text,
  // document_number text, source_document_type text, lines jsonb, source_document_id uuid,
  // auto_post boolean) -- CONFIRM this against the live function before trusting a failure
  // here means anything beyond "the signature moved."
  let book
  try {
    const { rows } = await setup.query(
      `select ab.id from mfin.accounting_book ab
       where ab.organization_id = 221 and ab.status = 'ACTIVE' and ab.book_type = 'PRIMARY' limit 1`
    )
    book = rows[0]?.id
    if (!book) throw new Error('no ACTIVE PRIMARY accounting_book for organization 221 -- seed one, or adjust GL_POSTING')
    await setup.query(
      `select mfin.fn_mfin_write_journal($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`,
      [
        221, book, LINE_DATE, 'RLS-REF-AM-0001', 'RLS/concurrency test fixture GL posting',
        'RLSTESTGL-0001', 'JOURNAL',
        JSON.stringify([
          { account_id: BANK_ACCOUNT_ID, debit: LINE_AMOUNT, credit: 0, description: 'test fixture' },
        ]),
        null, true,
      ]
    )
  } catch (e) {
    console.error('GL_POSTING failed -- fn_mfin_write_journal\'s signature or preconditions (an OPEN accounting period for org 221) likely differ from what this script assumes.')
    console.error(e.message)
    process.exit(1)
  }

  const clientA = await clientAsUser(USER_A)
  const clientB = await clientAsUser(USER_B)
  try {
    const results = await Promise.allSettled([
      clientA.query('select mfin.fn_mfin_bank_recon_auto_match($1) r', [RECON_ID]),
      clientB.query('select mfin.fn_mfin_bank_recon_auto_match($1) r', [RECON_ID]),
    ])

    const errors = results.filter((r) => r.status === 'rejected')
    expect('neither concurrent auto_match call errors (the advisory lock serializes them; it does not make either fail)', errors.length, 0)

    // The result, not just the absence of an error: exactly one CONFIRMED match for the
    // GL line, never two -- the double-confirm anomaly this scenario exists to rule out.
    const { rows: confirmedForLine } = await setup.query(
      `select count(*)::int as n from mfin.bank_reconciliation_match m
       join mfin.bank_statement_line l on l.id = m.statement_line_id
       where m.reconciliation_id = $1 and l.statement_id = (select statement_id from mfin.bank_reconciliation where id = $1)
         and m.status = 'CONFIRMED'`,
      [RECON_ID]
    )
    expect('exactly one CONFIRMED match exists for the reconciliation after both concurrent auto_match calls settle',
      confirmedForLine[0].n, 1)

    // Running a third time (sequentially, after the race) must change nothing: auto_match
    // is documented idempotent, and a race must not have left it in a state that isn't.
    const before = (await setup.query(
      `select count(*)::int as n from mfin.bank_reconciliation_match where reconciliation_id = $1`, [RECON_ID]
    )).rows[0].n
    await setup.query('select mfin.fn_mfin_bank_recon_auto_match($1) r', [RECON_ID])
    const after = (await setup.query(
      `select count(*)::int as n from mfin.bank_reconciliation_match where reconciliation_id = $1`, [RECON_ID]
    )).rows[0].n
    expect('a third, sequential auto_match call after the race changes nothing (still idempotent)', after, before)
  } finally {
    await clientA.end()
    await clientB.end()
  }
} finally {
  await setup.end()
}

console.log(failed === 0 ? '\nAll checks passed.' : `\n${failed} check(s) FAILED.`)
process.exit(failed === 0 ? 0 : 1)

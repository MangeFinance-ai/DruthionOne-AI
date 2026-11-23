#!/usr/bin/env node
/* global process, console */
// MFin v2 Sprint 2 concurrency scenario: 50 sessions create a customer invoice AT THE SAME TIME for one legal entity.
// fn_mfin_issue_document_number takes a row lock on the document_sequence row (one UPDATE ... RETURNING), so the 50 creates
// must serialize and receive 50 DISTINCT numbers, with no error and no gap.
//
// ⚠️ UNVERIFIED. Never run: no Docker or local Supabase stack existed when this was written (docs/mfin-v2/GAPS.md G1).
// Requires `supabase start`, the `pg` npm package (see README.md; not a project dependency, so it needs the owner's yes), every
// migration applied INCLUDING 20261108*, and the fixture that supabase/tests/mfin_sprint2_test.sql commits (organization SP2A,
// user dddddddd-0000-4000-8000-000000000001). Run that SQL test first, on the same LOCAL database.
//
//   node supabase/local-rls-concurrency-tests/04_parallel_ar_invoice_numbers.mjs

import { assertLocalOnly, readLocalConnectionConfig } from './lib/local-db-guard.mjs'
import { runParallelArNumbers } from './lib/parallel-ar-numbers.mjs'

const config = readLocalConnectionConfig()
assertLocalOnly(config)

let Client
try {
  ;({ Client } = await import('pg'))
} catch {
  console.error('The "pg" package is required and is not installed. See supabase/local-rls-concurrency-tests/README.md.')
  process.exit(1)
}

let result
try {
  result = await runParallelArNumbers(Client, config)
} catch (e) {
  console.error(String(e?.message ?? e))
  process.exit(1)
}
for (const c of result.checks) console.log(c.ok ? '✔' : '✘', c.label, c.detail)
process.exit(result.ok ? 0 : 1)

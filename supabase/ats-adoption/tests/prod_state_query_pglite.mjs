/* global process, console, URL */
// prod-state-query — proves scripts/mfin-prod-state-query.mjs's generated SQL actually
// distinguishes applied objects from unapplied ones against a real Postgres catalog.
//
// Runs the generator against a two-file synthetic fixture directory (one file applied to
// PGlite, one left unapplied), then runs the generated PROD_STATE_CHECK_QUERY.sql against
// that database and asserts: every object from the applied file reports present = true
// (and, for the one function, md5_matches = true); every object from the unapplied file
// reports present = false.
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/prod_state_query_pglite.mjs

import fs from 'fs'
import { execFileSync } from 'child_process'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')

const ROOT = new URL('../../../', import.meta.url).pathname
const FIXTURE_DIR = ROOT + 'supabase/ats-adoption/tests/fixtures/prod_state_query'
const APPLIED_SQL = FIXTURE_DIR + '/applied_fixture_PROPOSED.sql'
const REWRITE_MIGRATIONS_DIR = FIXTURE_DIR + '/migrations'
const REWRITE_SQL = REWRITE_MIGRATIONS_DIR + '/00_psq_rewrite_PROPOSED.sql'
const GENERATED_SQL = FIXTURE_DIR + '/PROD_STATE_CHECK_QUERY.sql'

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}

// 1. Generate PROD_STATE_CHECK_QUERY.sql, pointing --migrations-dir at a fixture migrations
// folder holding one in-place rewrite (the pg_temp.*_rewrite(...) + pinned after-md5 idiom
// real files like mfin_c16_2_01_org_today_PROPOSED.sql use), so this run also proves the
// rewrite-detection path, not just the plain CREATE path the rest of this file already covers.
execFileSync('node', [ROOT + 'scripts/mfin-prod-state-query.mjs', '--dir', FIXTURE_DIR, '--migrations-dir', REWRITE_MIGRATIONS_DIR], { stdio: 'inherit' })

if (!fs.existsSync(GENERATED_SQL)) {
  console.log('✘ generator did not write PROD_STATE_CHECK_QUERY.sql')
  process.exit(1)
}
const generated = fs.readFileSync(GENERATED_SQL, 'utf8')
expect('no DO blocks in generated SQL', /\bDO\s*\$/i.test(generated), false)
expect('no INSERT/UPDATE/DELETE in generated SQL', /\b(insert|update|delete)\b/i.test(generated), false)

// 2. Apply applied_fixture_PROPOSED.sql, then the in-place rewrite on top of it, to PGlite.
const db = new PGlite()
const q = async (s) => (await db.query(s)).rows
await db.exec('create role anon; create role authenticated; create role service_role;')
await db.exec(fs.readFileSync(APPLIED_SQL, 'utf8'))
await db.exec(fs.readFileSync(REWRITE_SQL, 'utf8'))

// 3. Run the generated read-only query.
const rows = await q(generated)
expect('generated query returned rows', rows.length > 0, true)

const byQualifiedName = Object.fromEntries(rows.map((r) => [`${r.object_type}:${r.qualified_name}`, r]))

// Applied objects: every one must report present = true.
const appliedExpected = [
  'table:public.psq_widget',
  'index:public.idx_psq_widget_name',
  'function:public.fn_psq_double(integer)',
  'function:public.fn_psq_widget_no_delete()',
  'view:public.v_psq_widget_names',
  'trigger:public.psq_widget.trg_psq_widget_no_delete',
  'policy:public.psq_widget.psq_widget_select',
  'grant:public.psq_widget :: authenticated :: SELECT',
  'column:public.psq_widget.notes',
  'constraint:public.psq_widget.psq_widget_name_uq',
  'rls:public.psq_widget (RLS enabled)',
  'reference-row:public.psq_reference_code[code=ALPHA]',
  'reference-row:public.psq_reference_code[code=ALPHA].label',
]
for (const key of appliedExpected) {
  const row = byQualifiedName[key]
  expect(`applied object present: ${key}`, row?.present, true)
}

// The function's live md5(prosrc) must match the md5 recorded from the file.
const fnRow = byQualifiedName['function:public.fn_psq_double(integer)']
expect('fn_psq_double md5_matches', fnRow?.md5_matches, true)
expect('fn_psq_double actual_md5 is non-null', typeof fnRow?.actual_md5 === 'string' && fnRow.actual_md5.length === 32, true)

// In-place rewrite: the checker must compare against the rewrite's pinned "after" md5,
// not fn_psq_rewrite_target's original CREATE body (which PGlite no longer has, since the
// rewrite really executed against it) — proving the override path end to end, not just
// that the generator parsed a rewrite directive.
const rewriteRow = byQualifiedName['function:public.fn_psq_rewrite_target()']
expect('rewritten function reports present', rewriteRow?.present, true)
expect('rewritten function md5_matches the rewrite\'s pinned after-md5, not the original CREATE body', rewriteRow?.md5_matches, true)
expect('rewritten function expected_md5 is the pinned after-md5', rewriteRow?.expected_md5, '574de4c9a95d7372377c1895fa3f37ed')
expect('rewritten function names the rewrite file, not the CREATE file, as the expected-md5 source',
  rewriteRow?.expected_md5_source_file?.endsWith('00_psq_rewrite_PROPOSED.sql'), true)

// Unapplied objects: every one must report present = false.
const unappliedExpected = [
  'table:public.psq_gadget',
  'index:public.idx_psq_gadget_label',
  'function:public.fn_psq_triple(integer)',
  'policy:public.psq_gadget.psq_gadget_select',
  'grant:public.psq_shared :: authenticated :: SELECT',
  'column:public.psq_shared.notes',
  'constraint:public.psq_shared.psq_shared_name_uq',
  'rls:public.psq_shared (RLS enabled)',
  'reference-row:public.psq_reference_code[code=BETA]',
  'reference-row:public.psq_reference_code[code=BETA].label',
]
for (const key of unappliedExpected) {
  const row = byQualifiedName[key]
  expect(`unapplied object missing: ${key}`, row?.present, false)
}

console.log(failed === 0 ? `\nAll checks passed (${rows.length} rows).` : `\n${failed} check(s) FAILED.`)
process.exit(failed === 0 ? 0 : 1)

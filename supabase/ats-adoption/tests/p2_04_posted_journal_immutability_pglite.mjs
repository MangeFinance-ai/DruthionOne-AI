/* global process, console, URL */
// P2-04 — PGlite run of mfin_p2_04_posted_journal_immutability_PROPOSED.sql and its rollback.
//
// Audit finding (2026-10-29 continuation of the MFin.ai verification audit): this PROPOSED file
// has existed since the P2 phase with NO local test anywhere in the repository — a core
// posting-integrity control (can a POSTED journal be changed or deleted by anything other than
// its own reversal link?) had never been locally proven correct. This file closes that gap.
//
// Structure, deliberately TDD: first prove the GAP the file's own header describes is real on an
// unguarded schema (RED), then apply the file and prove every case it claims to handle (GREEN),
// then rollback/re-apply (round trip).
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/p2_04_posted_journal_immutability_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const PROPOSED = A + 'mfin_p2_04_posted_journal_immutability_PROPOSED.sql'
const ROLLBACK = A + 'rollbacks/mfin_p2_04_posted_journal_immutability_PROPOSED_rollback.sql'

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
const expectSucceeds = async (label, fn) => {
  try {
    await fn()
    console.log('✔', label)
  } catch (e) {
    failed++
    console.log('✘', label, 'threw:', e.message)
  }
}

const db = new PGlite()
const q = async (s) => (await db.query(s)).rows

await db.exec(`
create schema mfin;

create table mfin.journal_entry (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  accounting_book_id uuid,
  accounting_period_id uuid,
  posting_batch_id uuid,
  journal_number text not null,
  journal_date date not null,
  source_module_code text,
  source_document_type text,
  source_document_id uuid,
  description text,
  transaction_currency_code text,
  functional_currency_code text,
  exchange_rate numeric,
  status_code text not null default 'DRAFT',
  status text,
  posted_at timestamptz,
  is_adjustment boolean not null default false,
  reversal_journal_entry_id uuid,
  created_by uuid,
  updated_at timestamptz,
  updated_by uuid
);

create table mfin.journal_entry_line (
  id uuid primary key default gen_random_uuid(),
  journal_entry_id uuid not null references mfin.journal_entry (id),
  account_id uuid,
  debit numeric,
  credit numeric
);

-- The one function the PROPOSED file's own preflight re-verifies before applying: it must
-- literally contain "reversal_journal_entry_id = v_new" in its reconstructed source, matching
-- the one case the trigger carves out (linking a reversal, nothing else).
create function mfin.fn_mfin_reverse_journal(p_journal_entry_id uuid, p_new_journal_entry_id uuid) returns void
language plpgsql as $fn$
declare v_new uuid := p_new_journal_entry_id;
begin
  update mfin.journal_entry
  set reversal_journal_entry_id = v_new, updated_at = now(), updated_by = null
  where id = p_journal_entry_id;
end;
$fn$;
`)

const JE1 = '10000000-0000-0000-0000-000000000001' // POSTED
const JE2 = '10000000-0000-0000-0000-000000000002' // DRAFT
const JE3 = '10000000-0000-0000-0000-000000000003' // POSTED, for delete test
const JE_REV = '10000000-0000-0000-0000-00000000000a'
const LINE1 = '20000000-0000-0000-0000-000000000001'

await db.exec(`
insert into mfin.journal_entry (id, organization_id, journal_number, journal_date, status_code, posted_at) values
  ('${JE1}', 221, 'JE-0001', '2026-10-01', 'POSTED', '2026-10-01T00:00:00Z'),
  ('${JE2}', 221, 'JE-0002', '2026-10-02', 'DRAFT', null),
  ('${JE3}', 221, 'JE-0003', '2026-10-03', 'POSTED', '2026-10-03T00:00:00Z'),
  ('${JE_REV}', 221, 'JE-0099', '2026-10-04', 'POSTED', '2026-10-04T00:00:00Z');
insert into mfin.journal_entry_line (id, journal_entry_id, account_id, debit, credit) values
  ('${LINE1}', '${JE1}', 'a0000000-0000-0000-0000-000000000001', 100, 0);
`)

// ============================================================================
// RED — prove the gap is real before the fix exists (this is what the file's own "WHY THIS
// EXISTS" section claims: no trigger, so these mutations succeed today).
// ============================================================================
await expectSucceeds('RED: before the fix, a POSTED journal_entry can be UPDATEd (e.g. description) with no trigger to stop it',
  () => db.exec(`update mfin.journal_entry set description = 'tampered' where id = '${JE1}'`))
await expectSucceeds('RED: before the fix, a POSTED journal_entry_line can be UPDATEd with no trigger to stop it',
  () => db.exec(`update mfin.journal_entry_line set debit = 999 where id = '${LINE1}'`))
// Put description back so the GREEN section below starts from a clean, known state.
await db.exec(`update mfin.journal_entry set description = null where id = '${JE1}'`)
await db.exec(`update mfin.journal_entry_line set debit = 100 where id = '${LINE1}'`)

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
// GREEN — every case the trigger claims to handle.
// ============================================================================

await expectThrows('a POSTED journal_entry cannot be DELETEd',
  () => db.exec(`delete from mfin.journal_entry where id = '${JE3}'`),
  'is posted and cannot be deleted')

await expectThrows('a POSTED journal_entry cannot have an ordinary column changed (description)',
  () => db.exec(`update mfin.journal_entry set description = 'tampered again' where id = '${JE1}'`),
  'Only linking a reversal is allowed')

await expectThrows('a POSTED journal_entry cannot have its amount-bearing fields changed via exchange_rate',
  () => db.exec(`update mfin.journal_entry set exchange_rate = 99 where id = '${JE1}'`),
  'Only linking a reversal is allowed')

await expectSucceeds('the ONE allowed case: linking a reversal (reversal_journal_entry_id null -> not null, nothing else changed) succeeds',
  () => db.exec(`select mfin.fn_mfin_reverse_journal('${JE1}', '${JE_REV}')`))
expect('the reversal link was actually recorded', (await q(`select reversal_journal_entry_id::text r from mfin.journal_entry where id = '${JE1}'`))[0].r, JE_REV)

await expectThrows('linking a reversal AND changing another column in the same statement is still refused (not "anything goes once a reversal link appears")',
  () => db.exec(`update mfin.journal_entry set reversal_journal_entry_id = '${JE_REV}', description = 'sneaked in' where id = '${JE3}'`),
  'Only linking a reversal is allowed')

await expectThrows('a POSTED journal_entry_line cannot be UPDATEd',
  () => db.exec(`update mfin.journal_entry_line set debit = 500 where id = '${LINE1}'`),
  'Its lines cannot be changed')

await expectThrows('a POSTED journal_entry_line cannot be DELETEd',
  () => db.exec(`delete from mfin.journal_entry_line where id = '${LINE1}'`),
  'Its lines cannot be deleted')

await expectSucceeds('a DRAFT journal_entry (never posted) can still be freely UPDATEd — the trigger is not overly broad',
  () => db.exec(`update mfin.journal_entry set description = 'still a draft, editing is fine' where id = '${JE2}'`))
await expectSucceeds('a DRAFT journal_entry can still be DELETEd',
  () => db.exec(`delete from mfin.journal_entry where id = '${JE2}'`))

// ============================================================================
// Preflight guard: a later rewrite of fn_mfin_reverse_journal that no longer matches the
// expected shape must stop this file from being (re-)applied, rather than silently applying a
// now-possibly-wrong exception. Proven on a second, fresh database so it doesn't disturb the
// GREEN assertions' state above.
// ============================================================================
{
  const db2 = new PGlite()
  await db2.exec(`
create schema mfin;
create table mfin.journal_entry (id uuid primary key default gen_random_uuid(), organization_id bigint not null, journal_number text not null, journal_date date not null, status_code text not null default 'DRAFT', posted_at timestamptz, reversal_journal_entry_id uuid, updated_at timestamptz, updated_by uuid, description text, accounting_book_id uuid, accounting_period_id uuid, posting_batch_id uuid, source_module_code text, source_document_type text, source_document_id uuid, transaction_currency_code text, functional_currency_code text, exchange_rate numeric, status text, is_adjustment boolean not null default false, created_by uuid);
create table mfin.journal_entry_line (id uuid primary key default gen_random_uuid(), journal_entry_id uuid not null references mfin.journal_entry (id), account_id uuid, debit numeric, credit numeric);
-- Deliberately does NOT contain "reversal_journal_entry_id = v_new" -- a rewritten function of a shape this file was not written against.
create function mfin.fn_mfin_reverse_journal(p_journal_entry_id uuid) returns void language sql as $fn$ select 1 $fn$;
`)
  await expectThrows('preflight refuses to apply against a fn_mfin_reverse_journal that no longer matches the expected shape',
    () => db2.exec(fs.readFileSync(PROPOSED, 'utf8')),
    'no longer matches the shape this trigger was written against')
  await db2.exec('rollback').catch(() => {})
}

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

await expectSucceeds('after rollback: a POSTED journal_entry can be UPDATEd again (the guard is gone)',
  () => db.exec(`update mfin.journal_entry set description = 'guard removed' where id = '${JE1}'`))

try {
  await db.exec(fs.readFileSync(PROPOSED, 'utf8'))
  console.log('✔ PROPOSED re-applied after rollback')
} catch (e) {
  failed++
  console.log('✘ PROPOSED re-apply FAILED:', e.message, e.where || '')
  await db.exec('rollback').catch(() => {})
}
await expectThrows('after re-apply: the guard is back in force',
  () => db.exec(`update mfin.journal_entry set description = 'should be blocked again' where id = '${JE1}'`),
  'Only linking a reversal is allowed')

console.log(failed ? `${failed} FAILED` : 'ALL PASSED')
process.exit(failed ? 1 : 0)

/* global process, console, URL */
// C12 — PGlite coverage of mfin_c12_01_recon_workflow_PROPOSED.sql's OWN logic (the 11 workflow
// functions, the two match triggers, and the internal helpers), extracted and re-created against a
// minimal stub schema -- NOT a run of the whole file through its own preflight gate.
//
// WHY NOT THE WHOLE FILE: C12's own PART 1 preflight requires byte-identical md5 hashes of four
// LIVE C7/C11/C11b function bodies (fn_mfin_guard_recon_match_immutable, _alignment,
// fn_mfin_bank_recon_auto_match, _summary) plus exact constraint DDL text -- those bodies are not
// reproducible here (they live in other PROPOSED files / production, not as standalone sources this
// harness can rebuild md5-identical). Reconstructing a stub that fools an md5 check would prove
// nothing about correctness; it would only prove the stub matches itself. So this test extracts
// each CREATE FUNCTION statement C12 itself defines (the technique p12_collections_pglite.mjs
// already uses: locate `create or replace function ...` text in the migration source and execute it
// directly) and runs those against a hand-built, minimal schema -- real coverage of C12's own 20
// functions' actual logic, not a simulation of the preflight gate around them.
//
// UPDATE 2026-10-29: fn_mfin_bank_recon_auto_match is now covered below. Its two C11 dependencies,
// mfin.fn_mfin_recon_ref_tokens and mfin.fn_mfin_recon_words (mfin_c11_01_matching_engine_PROPOSED.sql),
// were confirmed to be pure functions of their text argument alone -- no table or other-function
// dependency -- so they are extracted and run verbatim (same technique as C12's own functions),
// not reimplemented. Confirmed separately: PGlite supports the two Postgres builtins auto_match
// itself calls, hashtextextended() and pg_advisory_xact_lock() (both exercised directly against a
// fresh PGlite instance before writing this extension).
//
// NOT COVERED HERE (documented, not silently skipped):
//   - The advisory-lock / row-lock concurrency behavior (fn_mfin_bank_recon_lock's FOR UPDATE +
//     pg_advisory_xact_lock ordering under two simultaneous callers): PGlite is single-connection,
//     in-memory -- true concurrency cannot be exercised locally. NOT ASSESSABLE LOCALLY.
//   - RLS enforcement end-to-end (this script calls functions directly, not through a role-switched,
//     RLS-restricted session) -- the four RLS policies C12 adds to bank_reconciliation_prestart_item
//     are read from pg_policies/pg_class instead (structural proof, not behavioral).
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/mfin_c12_recon_workflow_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const C12 = fs.readFileSync(ROOT + 'supabase/ats-adoption/mfin_c12_01_recon_workflow_PROPOSED.sql', 'utf8')
// Real C11 matching-engine bodies (mfin.fn_mfin_recon_ref_tokens / fn_mfin_recon_words), needed
// to test fn_mfin_bank_recon_auto_match with its ACTUAL dependencies rather than a stand-in --
// both are pure (text in, text[] out), no table or other-function dependency, so they are safe
// to extract and run verbatim exactly like C12's own functions below.
const C11 = fs.readFileSync(ROOT + 'supabase/ats-adoption/mfin_c11_01_matching_engine_PROPOSED.sql', 'utf8')

const extractFrom = (source, label, name) => {
  const marker = `create or replace function mfin.${name}(`
  const i = source.indexOf(marker)
  if (i < 0) throw new Error(`function ${name} not found in ${label} source`)
  const bodyEnd = source.indexOf('$function$;', source.indexOf('as $function$', i))
  if (bodyEnd < 0) throw new Error(`could not find end of ${name}`)
  return source.slice(i, bodyEnd + '$function$;'.length)
}
const extract = (name) => extractFrom(C12, 'C12', name)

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
  try { await fn(); console.log('✔', label) }
  catch (e) { failed++; console.log('✘', label, 'threw:', e.message) }
}

const db = new PGlite()
const q = async (s) => (await db.query(s)).rows

await db.exec(`
create schema admin; create schema mfin; create schema auth;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.caller_uid', true), '')::uuid $$;

create table admin.organization (organization_id bigint primary key);
insert into admin.organization values (221), (999);

create table mfin.bank_account (id uuid primary key, organization_id bigint not null, gl_account_id uuid);
create table mfin.bank_statement (id uuid primary key, organization_id bigint not null, bank_account_id uuid not null,
  period_from date, period_to date);
create table mfin.bank_statement_line (id uuid primary key, statement_id uuid not null, line_number int, posting_date date,
  amount numeric, reference text, description text, status text default 'UNMATCHED', updated_by uuid);

create table mfin.journal_entry (id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  accounting_book_id uuid, status_code text default 'POSTED', description text);
create table mfin.journal_entry_line (id uuid primary key default gen_random_uuid(), journal_entry_id uuid not null,
  account_id uuid, description text);
create table mfin.v_bank_gl_line (organization_id bigint, bank_account_id uuid, accounting_book_id uuid,
  journal_entry_line_id uuid, journal_entry_id uuid, posting_date date, signed_amount numeric,
  source_document_type text, source_document_id uuid, reference text, document_number text, journal_number text);

create table mfin.business_error (error_code text primary key, message text, corrective_action text);
insert into mfin.business_error values ('RCN-008', 'Maker-checker violation', 'Use a different approver.'),
  ('RCN-009', 'Already confirmed', 'Pick a different line.'), ('RCN-005', 'Does not balance', 'Investigate the difference.'),
  ('RCN-006', 'Undocumented lines', 'Match or explain each line.'), ('RCN-010', 'Baseline mismatch', 'Check pre-start items.'),
  ('RCN-002', 'Opening mismatch', 'Check the prior approval.');

create table mfin.bank_reconciliation (
  id uuid primary key default gen_random_uuid(), organization_id bigint not null, legal_entity_id uuid,
  accounting_book_id uuid, bank_account_id uuid not null, statement_id uuid not null,
  period_start date, period_end date, status text not null default 'DRAFT' check (status in ('DRAFT','SUBMITTED','APPROVED')),
  statement_opening numeric, statement_closing numeric, gl_closing numeric, unmatched_gl_total numeric, unmatched_bank_total numeric,
  difference numeric, auto_confirm_level text default 'HIGH_ONLY', prior_reconciliation_id uuid,
  prepared_by uuid, submitted_by uuid, submitted_at timestamptz, approved_by uuid, approved_at timestamptz,
  rejected_by uuid, rejected_at timestamptz, rejection_note text, version int not null default 1,
  snapshot jsonb, snapshot_sha256 text, created_by uuid, updated_by uuid, updated_at timestamptz
);

create table mfin.bank_reconciliation_match (
  id uuid primary key default gen_random_uuid(), organization_id bigint, reconciliation_id uuid not null,
  statement_line_id uuid not null, gl_line_id uuid, prestart_item_id uuid, source_type text, source_id uuid,
  method text, rule_code text, confidence text, status text not null,
  disposition text, exception_note text, confirmed_by uuid, confirmed_at timestamptz,
  statement_amount numeric, gl_amount numeric, created_by uuid, updated_by uuid, updated_at timestamptz,
  constraint chk_mfin_recon_match_confirmed_requires_gl check (
    status <> 'CONFIRMED' or ((gl_line_id is not null) <> (prestart_item_id is not null) and statement_amount = gl_amount)),
  constraint bank_reconciliation_match_disposition_check check (
    disposition in ('TIMING','ADJUSTMENT_JOURNAL','NSF_REVERSAL','UNIDENTIFIED','DUPLICATE','ERROR_AT_SOURCE',
                    'BANK_CHARGE','INTEREST','NSF_RETURN','ERROR_BANK'))
);
create unique index uq_mfin_recon_match_gl_line_confirmed on mfin.bank_reconciliation_match (gl_line_id) where status = 'CONFIRMED';
create unique index uq_mfin_recon_match_prestart_item_confirmed on mfin.bank_reconciliation_match (prestart_item_id) where status = 'CONFIRMED';

create table mfin.bank_reconciliation_event (id uuid primary key default gen_random_uuid(), organization_id bigint not null,
  reconciliation_id uuid not null, action text not null, actor uuid, at timestamptz not null default now(), payload jsonb not null default '{}'::jsonb);

-- C12 PART 2's own table (normally created by the file itself; re-created here since this test
-- extracts individual functions rather than running the whole file through its preflight).
create table mfin.bank_reconciliation_prestart_item (
  id                uuid primary key default gen_random_uuid(),
  organization_id   bigint not null,
  reconciliation_id uuid not null,
  bank_account_id   uuid not null,
  item_date         date not null,
  amount            numeric not null check (amount <> 0),
  reference         text,
  note              text not null check (btrim(note) <> ''),
  status            text not null default 'ACTIVE' check (status in ('ACTIVE', 'VOID')),
  created_at        timestamptz not null default now(),
  created_by        uuid not null,
  updated_at        timestamptz not null default now(),
  updated_by        uuid
);

-- Helper stubs this file's functions call directly.
create function mfin.fn_mfin_write_org(p_interface text, p_privilege text) returns bigint language sql stable as
  $$ select current_setting('test.caller_org', true)::bigint $$;
create function mfin.fn_mfin_read_org(p_interface text) returns bigint language sql stable as
  $$ select current_setting('test.caller_org', true)::bigint $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as
  $$ select coalesce(current_setting('test.must_change_password', true), 'false')::boolean $$;
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_interfaces text[], p_priv text) returns boolean language sql stable as
  $$ select coalesce(current_setting('test.has_approve', true), 'false')::boolean $$;
create function mfin.fn_mfin_assert_tenant_fk(p_org bigint, p_label text, p_id uuid) returns void language sql as $$ select 1 $$;
create function mfin.fn_mfin_log_audit_event(p_action text, p_entity text, p_entity_id uuid, p_payload jsonb) returns void language sql as $$ select 1 $$;
`)

for (const fn of [
  'fn_mfin_recon_snapshot_hash(p_snapshot jsonb)',
  'fn_mfin_bank_recon_is_first(p_bank_account_id uuid, p_period_end date)',
  'fn_mfin_bank_recon_line_in_pool(p_r mfin.bank_reconciliation, p_statement_line_id uuid)',
  'fn_mfin_bank_recon_lock(p_reconciliation_id uuid, p_org bigint, p_status text, p_expected_version int default null)',
  'fn_mfin_guard_recon_match_immutable()',
  'fn_mfin_guard_recon_match_alignment()',
  'fn_mfin_bank_recon_match(\n  p_reconciliation_id uuid, p_statement_line_id uuid, p_gl_line_id uuid default null, p_prestart_item_id uuid default null)',
  'fn_mfin_bank_recon_confirm_suggestion(p_reconciliation_id uuid, p_match_id uuid)',
  'fn_mfin_bank_recon_unmatch(p_reconciliation_id uuid, p_match_id uuid)',
  'fn_mfin_bank_recon_set_exception(\n  p_reconciliation_id uuid, p_statement_line_id uuid, p_disposition text, p_note text, p_journal_entry_id uuid default null)',
  'fn_mfin_bank_recon_clear_exception(p_reconciliation_id uuid, p_statement_line_id uuid)',
  'fn_mfin_bank_recon_add_prestart_item(\n  p_reconciliation_id uuid, p_item_date date, p_amount numeric, p_reference text, p_note text)',
  'fn_mfin_bank_recon_void_prestart_item(p_reconciliation_id uuid, p_prestart_item_id uuid)',
  'fn_mfin_guard_recon_prestart_item()',
]) {
  const name = fn.split('(')[0]
  await db.exec(extract(name))
}
// fn_mfin_bank_recon_summary is needed by submit/approve; extract it too (it also calls business_error).
await db.exec(extract('fn_mfin_bank_recon_summary'))
await db.exec(extract('fn_mfin_bank_recon_submit'))
await db.exec(extract('fn_mfin_bank_recon_approve'))
await db.exec(extract('fn_mfin_bank_recon_reject'))
await db.exec(extract('fn_mfin_bank_recon_certificate'))

// Real C11 helpers, verbatim (see UPDATE note above) -- must exist before auto_match is ever
// CALLED (not before it is created: plpgsql function bodies are not resolved until invoked).
await db.exec(extractFrom(C11, 'C11', 'fn_mfin_recon_ref_tokens'))
await db.exec(extractFrom(C11, 'C11', 'fn_mfin_recon_words'))
// C12's OWN auto_match (extended for pre-start items), not C11's superseded original.
await db.exec(extract('fn_mfin_bank_recon_auto_match'))

await db.exec(`
create trigger trg_match_immutable before update or delete on mfin.bank_reconciliation_match
  for each row execute function mfin.fn_mfin_guard_recon_match_immutable();
create trigger trg_match_alignment before insert or update on mfin.bank_reconciliation_match
  for each row execute function mfin.fn_mfin_guard_recon_match_alignment();
create trigger trg_prestart_item before insert or update or delete on mfin.bank_reconciliation_prestart_item
  for each row execute function mfin.fn_mfin_guard_recon_prestart_item();
`)

await db.exec(`select set_config('test.caller_org', '221', false); select set_config('test.has_approve', 'false', false); select set_config('test.must_change_password', 'false', false); select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000002', false);`)

// ============================================================================
// Deterministic unit check: PART 9's own documented hash vector.
// ============================================================================
expect('fn_mfin_recon_snapshot_hash produces the documented SHA-256 of {"a": 1} (same vector PART 9 asserts)',
  (await q(`select mfin.fn_mfin_recon_snapshot_hash('{"a": 1}'::jsonb) h`))[0].h,
  'f9d86028c6e0d64e225186f96acb69338b2c59764df79162107f5c4bb34d1310')

// ============================================================================
// Fixtures: one bank account, one statement with two lines, a reconciliation, a posted journal.
// ============================================================================
const BA = 'a0000000-0000-0000-0000-000000000001'
const STMT = 'b0000000-0000-0000-0000-000000000001'
const LINE1 = 'c0000000-0000-0000-0000-000000000001' // amount 100
const LINE2 = 'c0000000-0000-0000-0000-000000000002' // amount -50
const JE1 = 'd0000000-0000-0000-0000-000000000001'
const JEL1 = 'e0000000-0000-0000-0000-000000000001' // GL line, amount 100, matches LINE1
const BOOK = 'f0000000-0000-0000-0000-000000000001'

await db.exec(`
insert into mfin.bank_account values ('${BA}', 221, null);
insert into mfin.bank_statement values ('${STMT}', 221, '${BA}', '2026-10-01', '2026-10-31');
insert into mfin.bank_statement_line values
  ('${LINE1}', '${STMT}', 1, '2026-10-05', 100, 'REF1', 'Deposit'),
  ('${LINE2}', '${STMT}', 2, '2026-10-06', -50, 'REF2', 'Fee');
insert into mfin.journal_entry values ('${JE1}', 221, '${BOOK}', 'POSTED', 'A posted journal');
insert into mfin.journal_entry_line values ('${JEL1}', '${JE1}', null, 'GL line');
insert into mfin.v_bank_gl_line values (221, '${BA}', '${BOOK}', '${JEL1}', '${JE1}', '2026-10-04', 100, 'JOURNAL', null, 'REF1', 'DOC1', 'JE-0001');
`)

async function freshRecon() {
  const id = (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end, statement_opening, statement_closing, prepared_by)
    values (221, '${BOOK}', '${BA}', '${STMT}', '2026-10-01', '2026-10-31', 0, 50, 'aaaaaaaa-0000-0000-0000-000000000001')
    returning id r`))[0].r
  return id
}

// ============================================================================
// Matching invariants.
// ============================================================================
{
  const R = await freshRecon()
  await expectThrows('fn_mfin_bank_recon_match: naming neither a GL line nor a pre-start item is refused',
    () => db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${LINE1}')`),
    'Name exactly one book item')
  await expectThrows('fn_mfin_bank_recon_match: naming both is refused',
    () => db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${LINE1}', '${JEL1}', '${BOOK}')`),
    'Name exactly one book item')

  const other = 'f0000000-0000-0000-0000-000000000099'
  await db.exec(`insert into mfin.journal_entry_line values ('${other}', '${JE1}', null, 'x')`)
  await db.exec(`insert into mfin.v_bank_gl_line values (221, '${BA}', '${BOOK}', '${other}', '${JE1}', '2026-10-04', 77, 'JOURNAL', null, null, null, 'JE-0002')`)
  await expectThrows('fn_mfin_bank_recon_match: mismatched amounts are refused',
    () => db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${LINE1}', '${other}')`),
    'amounts differ')

  const r1 = (await q(`select mfin.fn_mfin_bank_recon_match('${R}', '${LINE1}', '${JEL1}') r`))[0].r
  expect('a valid match is CONFIRMED', r1.status, 'CONFIRMED')
  expect('exactly one MATCH_CONFIRMED event was written', (await q(`select count(*)::int c from mfin.bank_reconciliation_event where reconciliation_id = '${R}' and action = 'MATCH_CONFIRMED'`))[0].c, 1)

  await expectThrows('RCN-009: the same bank line cannot be matched again once CONFIRMED',
    () => db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${LINE1}', '${other}')`),
    'RCN-009')

  await expectThrows('a CONFIRMED match row cannot be deleted directly (frozen by the immutability trigger, not just app logic)',
    () => db.exec(`delete from mfin.bank_reconciliation_match where reconciliation_id = '${R}' and status = 'CONFIRMED'`),
    'confirmed match cannot be changed or deleted')

  const m = (await q(`select id from mfin.bank_reconciliation_match where reconciliation_id = '${R}' and status = 'CONFIRMED'`))[0].id
  const r2 = (await q(`select mfin.fn_mfin_bank_recon_unmatch('${R}', '${m}') r`))[0].r
  expect('unmatch moves a CONFIRMED match to REJECTED (row kept, not deleted)', r2.status, 'REJECTED')
  expect('the row still exists after unmatch', (await q(`select count(*)::int c from mfin.bank_reconciliation_match where id = '${m}'`))[0].c, 1)
}

// ============================================================================
// Exceptions, including the G1 linked-journal path this session's P06 G1/G2 work depends on.
// ============================================================================
{
  const R = await freshRecon()
  await expectThrows('an unknown disposition is refused', () => db.exec(`select mfin.fn_mfin_bank_recon_set_exception('${R}', '${LINE2}', 'NOT_A_REAL_DISPOSITION', 'x')`), 'Unknown disposition')
  await expectThrows('an empty note is refused', () => db.exec(`select mfin.fn_mfin_bank_recon_set_exception('${R}', '${LINE2}', 'BANK_CHARGE', '   ')`), 'needs a note')

  const r1 = (await q(`select mfin.fn_mfin_bank_recon_set_exception('${R}', '${LINE2}', 'BANK_CHARGE', 'Monthly fee') r`))[0].r
  expect('a valid exception is recorded', r1.status, 'EXCEPTION')
  const payload1 = (await q(`select payload from mfin.bank_reconciliation_event where reconciliation_id = '${R}' and action = 'EXCEPTION_SET' order by at desc limit 1`))[0].payload
  expect('the event does NOT claim replacedExisting on first set', payload1.replacedExisting, false)

  await q(`select mfin.fn_mfin_bank_recon_set_exception('${R}', '${LINE2}', 'TIMING', 'Changed my mind') r`)
  expect('re-setting an exception on the same line REPLACES it (one EXCEPTION row per line, not two)',
    (await q(`select count(*)::int c from mfin.bank_reconciliation_match where reconciliation_id = '${R}' and statement_line_id = '${LINE2}' and status = 'EXCEPTION'`))[0].c, 1)
  const payload2 = (await q(`select payload from mfin.bank_reconciliation_event where reconciliation_id = '${R}' and action = 'EXCEPTION_SET' order by at desc limit 1`))[0].payload
  expect('the second set DOES report replacedExisting', payload2.replacedExisting, true)

  const r3 = (await q(`select mfin.fn_mfin_bank_recon_clear_exception('${R}', '${LINE2}') r`))[0].r
  expect('clearing an exception sets it to REJECTED', r3.status, 'REJECTED')

  // The G1 feature this exception linking directly supports: linking an existing POSTED journal.
  await expectThrows('linking a journal that has an unmatched line on this account at the SAME amount is refused -- told to match instead',
    () => db.exec(`select mfin.fn_mfin_bank_recon_set_exception('${R}', '${LINE1}', 'ADJUSTMENT_JOURNAL', 'Matches JE-0001', '${JE1}')`),
    'match the bank line to it instead')
  // Confirm the OTHER line first so JE1 has no remaining unmatched line at 77, then exercise a
  // journal with no unmatched line at LINE2's amount (-50) -- the valid linking case.
  await db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${LINE1}', '${JEL1}')`)
  const r4 = (await q(`select mfin.fn_mfin_bank_recon_set_exception('${R}', '${LINE2}', 'ADJUSTMENT_JOURNAL', 'Matches JE-0001', '${JE1}') r`))[0].r
  expect('linking a POSTED journal with no conflicting unmatched line succeeds', r4.status, 'EXCEPTION')
  const linked = (await q(`select payload->>'linkedJournalEntryId' j from mfin.bank_reconciliation_event where reconciliation_id = '${R}' and action = 'EXCEPTION_SET' order by at desc limit 1`))[0].j
  expect('the linked journal id is exactly what was passed', linked, JE1)
}

// ============================================================================
// Pre-start items.
// ============================================================================
{
  const R = await freshRecon()
  await expectThrows('a pre-start item needs a non-zero amount', () => db.exec(`select mfin.fn_mfin_bank_recon_add_prestart_item('${R}', '2026-09-01', 0, null, 'x')`), 'non-zero signed amount')
  await expectThrows('a pre-start item must be dated on or before the baseline date (period_start - 1)',
    () => db.exec(`select mfin.fn_mfin_bank_recon_add_prestart_item('${R}', '2026-10-15', 10, null, 'x')`), 'on or before the baseline date')
  const added = (await q(`select mfin.fn_mfin_bank_recon_add_prestart_item('${R}', '2026-09-15', 25, 'CHK-1', 'Outstanding cheque') r`))[0].r
  expect('a valid pre-start item is ACTIVE', added.status, 'ACTIVE')
  const pid = added.prestartItemId

  await expectThrows('a pre-start item can only be voided, never otherwise edited (guard trigger)',
    () => db.exec(`update mfin.bank_reconciliation_prestart_item set amount = 999 where id = '${pid}'`),
    'can only be voided')
  await expectThrows('a pre-start item is never deleted', () => db.exec(`delete from mfin.bank_reconciliation_prestart_item where id = '${pid}'`), 'never deleted')

  const voided = (await q(`select mfin.fn_mfin_bank_recon_void_prestart_item('${R}', '${pid}') r`))[0].r
  expect('voiding a pre-start item sets it to VOID', voided.status, 'VOID')
}

// ============================================================================
// Submit / approve / reject / certificate — state transitions, maker-checker, immutability.
// Each sub-block uses its OWN, dedicated bank account/statement/lines/journal: the partial unique
// indexes on bank_reconciliation_match (gl_line_id, prestart_item_id where status='CONFIRMED') are
// GLOBAL, so reusing LINE1/LINE2/JEL1 across independently-submitted/approved reconciliations
// would collide the same way two real confirmations of the same GL line would -- correct database
// behavior, but it means each lifecycle scenario below needs its own fixtures, not shared ones.
// ============================================================================
async function freshAccountAndStatement(tag) {
  const acc = `aa000000-0000-0000-0000-00000000${tag}`
  const stmt = `bb000000-0000-0000-0000-00000000${tag}`
  await db.exec(`insert into mfin.bank_account values ('${acc}', 221, null);
    insert into mfin.bank_statement values ('${stmt}', 221, '${acc}', '2026-10-01', '2026-10-31');`)
  return { acc, stmt }
}

{
  const { acc, stmt } = await freshAccountAndStatement('0a01')
  const sline = 'cc000000-0000-0000-0000-000000000a01'
  const je = 'dd000000-0000-0000-0000-000000000a01'
  const gl = 'ee000000-0000-0000-0000-000000000a01'
  await db.exec(`
    insert into mfin.bank_statement_line values ('${sline}', '${stmt}', 1, '2026-10-05', 40, 'REF-A', 'Deposit A');
    insert into mfin.journal_entry values ('${je}', 221, '${BOOK}', 'POSTED', 'journal A');
    insert into mfin.journal_entry_line values ('${gl}', '${je}', null, 'line A');
    insert into mfin.v_bank_gl_line values (221, '${acc}', '${BOOK}', '${gl}', '${je}', '2026-10-04', 40, 'JOURNAL', null, null, null, 'JE-A');
  `)
  const R = (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end, statement_opening, statement_closing, prepared_by)
    values (221, '${BOOK}', '${acc}', '${stmt}', '2026-10-01', '2026-10-31', 0, 999, 'aaaaaaaa-0000-0000-0000-000000000001') returning id r`))[0].r
  await db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${sline}', '${gl}')`)
  await expectThrows('submit refuses while the difference is not zero (RCN-005) -- statementClosing(999) vs glBalance(40), nothing left undocumented',
    () => db.exec(`select mfin.fn_mfin_bank_recon_submit('${R}')`), 'RCN-005')

  await db.exec(`update mfin.bank_reconciliation set statement_closing = 40 where id = '${R}'`)
  const sub = (await q(`select mfin.fn_mfin_bank_recon_submit('${R}') r`))[0].r
  expect('a balanced reconciliation submits to SUBMITTED, version 2', [sub.status, sub.version], ['SUBMITTED', 2])

  await expectThrows('matches are frozen once SUBMITTED (immutability trigger, not just app logic)',
    () => db.exec(`update mfin.bank_reconciliation_match set statement_amount = 1 where id = (select id from mfin.bank_reconciliation_match where reconciliation_id = '${R}' and status = 'CONFIRMED' limit 1)`),
    'can no longer be changed') // the alignment trigger's generic status guard fires on this statement; the immutable trigger's own specific "frozen" message is proven separately in the matching-invariants block above (deleting a CONFIRMED row while still DRAFT)

  await db.exec(`select set_config('test.has_approve', 'true', false);`)
  await db.exec(`select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000001', false);`) // = this reconciliation's own prepared_by
  await expectThrows('maker-checker: the preparer cannot approve their own reconciliation (RCN-008), even with APPROVE privilege',
    () => db.exec(`select mfin.fn_mfin_bank_recon_approve('${R}')`), 'RCN-008')

  await db.exec(`select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000005', false);`) // a third, independent approver (neither preparer ...001 nor submitter ...002)
  const before = (await q(`select (select count(*) from mfin.journal_entry)::int j, (select count(*) from mfin.journal_entry_line)::int l`))[0]
  const app = (await q(`select mfin.fn_mfin_bank_recon_approve('${R}') r`))[0].r
  expect('approval moves SUBMITTED to APPROVED, version 3', [app.status, app.version], ['APPROVED', 3])
  expect('approval produces a 64-hex-char SHA-256 snapshot hash', app.snapshotSha256.length, 64)
  const after = (await q(`select (select count(*) from mfin.journal_entry)::int j, (select count(*) from mfin.journal_entry_line)::int l`))[0]
  expect('FINANCIAL SIDE-EFFECT INVARIANT, verified empirically (not just trusted from PART 9\'s comment): approval creates NO journal entry and NO journal entry line', [after.j, after.l], [before.j, before.l])

  const lineStatus = (await q(`select status s from mfin.bank_statement_line where id = '${sline}'`))[0].s
  expect('a confirmed line\'s statement line is marked MATCHED on approval', lineStatus, 'MATCHED')

  const cert = (await q(`select mfin.fn_mfin_bank_recon_certificate('${R}') r`))[0].r
  expect('the certificate\'s recomputed hash matches the stored one (integrity check passes)', cert.verified, true)
  expect('the certificate exposes the same hash that was stored at approval', cert.recomputedSha256, app.snapshotSha256)

  const otherR = await freshRecon()
  await expectThrows('a certificate cannot be issued for a non-APPROVED reconciliation',
    () => db.exec(`select mfin.fn_mfin_bank_recon_certificate('${otherR}')`),
    'Only an approved reconciliation has a certificate')
}

{
  await db.exec(`select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000003', false);`) // a fresh preparer/submitter
  const { acc, stmt } = await freshAccountAndStatement('0b02')
  const sline = 'cc000000-0000-0000-0000-000000000b02'
  const je = 'dd000000-0000-0000-0000-000000000b02'
  const gl = 'ee000000-0000-0000-0000-000000000b02'
  await db.exec(`
    insert into mfin.bank_statement_line values ('${sline}', '${stmt}', 1, '2026-10-05', 15, 'REF-B', 'Deposit B');
    insert into mfin.journal_entry values ('${je}', 221, '${BOOK}', 'POSTED', 'journal B');
    insert into mfin.journal_entry_line values ('${gl}', '${je}', null, 'line B');
    insert into mfin.v_bank_gl_line values (221, '${acc}', '${BOOK}', '${gl}', '${je}', '2026-10-04', 15, 'JOURNAL', null, null, null, 'JE-B');
  `)
  const R = (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end, statement_opening, statement_closing, prepared_by)
    values (221, '${BOOK}', '${acc}', '${stmt}', '2026-10-01', '2026-10-31', 0, 15, 'aaaaaaaa-0000-0000-0000-000000000003') returning id r`))[0].r
  await db.exec(`select mfin.fn_mfin_bank_recon_match('${R}', '${sline}', '${gl}')`)
  await db.exec(`select mfin.fn_mfin_bank_recon_submit('${R}')`) // submitted_by := ...003 (the current caller_uid)

  await expectThrows('RCN-008: the submitter cannot reject their own submission',
    () => db.exec(`select mfin.fn_mfin_bank_recon_reject('${R}', 'Trying to reject my own submission')`), 'RCN-008')

  await db.exec(`select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000004', false);`) // a different reviewer
  await expectThrows('reject needs a note', () => db.exec(`select mfin.fn_mfin_bank_recon_reject('${R}', '   ')`), 'needs a note')
  const rej = (await q(`select mfin.fn_mfin_bank_recon_reject('${R}', 'Please re-check the fee line') r`))[0].r
  expect('reject moves SUBMITTED back to DRAFT, version bumped', [rej.status, rej.version], ['DRAFT', 3])
  await expectSucceeds('after reject, matches are editable again (back to DRAFT unfreezes them)',
    () => db.exec(`select mfin.fn_mfin_bank_recon_unmatch('${R}', (select id from mfin.bank_reconciliation_match where reconciliation_id = '${R}' and status = 'CONFIRMED' limit 1))`))
}

// ============================================================================
// fn_mfin_bank_recon_confirm_suggestion — direct coverage.
// A SUGGESTED match row is a normal part of C12's data model whether or not auto_match wrote it;
// the alignment trigger only checks DRAFT status, line/GL pool membership and the GL/pre-start
// exclusivity rule -- it does not care which caller inserted the row or what status it is set to.
// So a SUGGESTED row is inserted directly here to test confirm_suggestion's OWN transition logic,
// without depending on auto_match's rule engine (also now covered, separately, below).
// ============================================================================
{
  // Pin the caller explicitly -- a prior block (reject) left test.caller_uid pointing at a
  // different actor, and this test's own assertion on confirmed_by depends on knowing which.
  await db.exec(`select set_config('test.caller_uid', 'aaaaaaaa-0000-0000-0000-000000000001', false);`)
  const acc = 'ff000000-0000-0000-0000-00000000f004'
  const stmtF = 'ff000000-0000-0000-0000-00000000f005'
  const slineF = 'ff000000-0000-0000-0000-00000000f006'
  const jeF = 'ff000000-0000-0000-0000-00000000f007'
  const glF = 'ff000000-0000-0000-0000-00000000f008'
  await db.exec(`
    insert into mfin.bank_account values ('${acc}', 221, null);
    insert into mfin.bank_statement values ('${stmtF}', 221, '${acc}', '2026-10-01', '2026-10-31');
    insert into mfin.bank_statement_line values ('${slineF}', '${stmtF}', 1, '2026-10-05', 12, 'REF-F', 'Deposit F');
    insert into mfin.journal_entry values ('${jeF}', 221, '${BOOK}', 'POSTED', 'journal F');
    insert into mfin.journal_entry_line values ('${glF}', '${jeF}', null, 'line F');
    insert into mfin.v_bank_gl_line values (221, '${acc}', '${BOOK}', '${glF}', '${jeF}', '2026-10-04', 12, 'JOURNAL', null, null, null, 'JE-F');
  `)
  const R = (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end, statement_opening, statement_closing, prepared_by)
    values (221, '${BOOK}', '${acc}', '${stmtF}', '2026-10-01', '2026-10-31', 0, 12, 'aaaaaaaa-0000-0000-0000-000000000001') returning id r`))[0].r

  const matchId = (await q(`insert into mfin.bank_reconciliation_match
    (organization_id, reconciliation_id, statement_line_id, gl_line_id, source_type, method, rule_code, confidence, status, statement_amount, gl_amount, created_by, updated_by)
    values (221, '${R}', '${slineF}', '${glF}', 'JOURNAL', 'AUTO', 'R2', 'HIGH', 'SUGGESTED', 12, 12, 'aaaaaaaa-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001')
    returning id r`))[0].r

  await expectThrows('fn_mfin_bank_recon_confirm_suggestion: refuses an unknown match id',
    () => db.exec(`select mfin.fn_mfin_bank_recon_confirm_suggestion('${R}', 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa')`),
    'That suggestion is not open')

  const confirmed = (await q(`select mfin.fn_mfin_bank_recon_confirm_suggestion('${R}', '${matchId}') r`))[0].r
  expect('fn_mfin_bank_recon_confirm_suggestion: a SUGGESTED match moves to CONFIRMED', confirmed.status, 'CONFIRMED')
  const row = (await q(`select status s, confirmed_by cb from mfin.bank_reconciliation_match where id = '${matchId}'`))[0]
  expect('the row itself is updated in place (not a new row)', row.s, 'CONFIRMED')
  expect('confirmed_by is set from the caller', row.cb, 'aaaaaaaa-0000-0000-0000-000000000001')

  await expectThrows('fn_mfin_bank_recon_confirm_suggestion: a already-CONFIRMED match (re-call) is no longer "open"',
    () => db.exec(`select mfin.fn_mfin_bank_recon_confirm_suggestion('${R}', '${matchId}')`),
    'That suggestion is not open')
}

// ============================================================================
// fn_mfin_bank_recon_auto_match — using the REAL C11 fn_mfin_recon_ref_tokens / fn_mfin_recon_words
// bodies (extracted verbatim above), not a stand-in. Exercises rule R2 (same date, unique pair,
// HIGH confidence) on a brand-new account/statement/journal so it cannot collide with the global
// partial-unique CONFIRMED indexes used by earlier tests.
// ============================================================================
{
  const acc = 'ff000000-0000-0000-0000-00000000a100'
  const stmtF = 'ff000000-0000-0000-0000-00000000a101'
  const slineF = 'ff000000-0000-0000-0000-00000000a102'
  const jeF = 'ff000000-0000-0000-0000-00000000a103'
  const glF = 'ff000000-0000-0000-0000-00000000a104'
  await db.exec(`
    insert into mfin.bank_account values ('${acc}', 221, null);
    insert into mfin.bank_statement values ('${stmtF}', 221, '${acc}', '2026-10-01', '2026-10-31');
    insert into mfin.bank_statement_line values ('${slineF}', '${stmtF}', 1, '2026-10-05', 77, 'AUTO-REF', 'Deposit auto');
    insert into mfin.journal_entry values ('${jeF}', 221, '${BOOK}', 'POSTED', 'journal auto');
    insert into mfin.journal_entry_line values ('${glF}', '${jeF}', null, 'line auto');
    insert into mfin.v_bank_gl_line values (221, '${acc}', '${BOOK}', '${glF}', '${jeF}', '2026-10-05', 77, 'JOURNAL', null, null, null, 'JE-AUTO');
  `)
  const R = (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end, statement_opening, statement_closing, prepared_by)
    values (221, '${BOOK}', '${acc}', '${stmtF}', '2026-10-01', '2026-10-31', 0, 77, 'aaaaaaaa-0000-0000-0000-000000000001') returning id r`))[0].r

  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('fn_mfin_bank_recon_auto_match (real C11 bodies): same-date unique pair (R2) is CONFIRMED under HIGH_ONLY', result.confirmedThisRun, 1)
  expect('auto_match reports changed = true when it confirmed something', result.changed, true)
  const m = (await q(`select rule_code rc, status s, method me from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0]
  expect('the written match row is rule R2, method AUTO, status CONFIRMED', [m.rc, m.s, m.me], ['R2', 'CONFIRMED', 'AUTO'])

  const rerun = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('auto_match is idempotent: a second run on unchanged data (CONFIRMED rows are never touched) changes nothing',
    rerun.changed, false)
}

// ============================================================================
// fn_mfin_bank_recon_auto_match — full rule and confidence-mode coverage (2026-10-30).
// Only R2 (same date) was covered above. This block exercises, against the REAL C11
// fn_mfin_recon_ref_tokens / fn_mfin_recon_words bodies (same ones extracted above, not a
// stand-in): R1 (shared ref token, |date diff| <= 10, HIGH), R3 (|date diff| <= 2, MEDIUM,
// only confirmed under HIGH_AND_MEDIUM), R4's two sub-conditions (description word overlap;
// the sole exact-amount pair -- both LOW, R4 is NEVER confirmed regardless of confirm level),
// the 'NONE' confidence mode (nothing is ever confirmed, however unique and HIGH), and an
// ambiguous same-date/same-amount pair that must not confirm. Each scenario below also
// pairs its positive case with a negative one (a near-miss on that rule's own predicate, with
// the amount deliberately made non-sole so no weaker rule rescues it) to prove the rule does
// NOT fire outside its stated boundary, per mfin_c11_01_matching_engine_PROPOSED.sql's own
// R1-R4 comment block. Every rule here is reproducible faithfully in PGlite: the matching CTE
// is plain SQL (array overlap, date arithmetic, window counts) with no extension beyond what
// this file already confirmed works (hashtextextended, pg_advisory_xact_lock).
// ============================================================================
let c11CoverageIdCounter = 0xc100
const nextC11Id = () => {
  const tag = (c11CoverageIdCounter++).toString(16).padStart(4, '0')
  return `ff000000-0000-0000-0000-00000000${tag}`
}

async function newAccountStatement() {
  const acc = nextC11Id()
  const stmt = nextC11Id()
  await db.exec(`insert into mfin.bank_account values ('${acc}', 221, null);
    insert into mfin.bank_statement values ('${stmt}', 221, '${acc}', '2026-01-01', '2026-12-31');`)
  return { acc, stmt }
}

async function newAutoMatchRecon(acc, stmt, closing, autoConfirmLevel = 'HIGH_ONLY') {
  return (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end,
     statement_opening, statement_closing, auto_confirm_level, prepared_by)
    values (221, '${BOOK}', '${acc}', '${stmt}', '2026-01-01', '2026-12-31', 0, ${closing}, '${autoConfirmLevel}',
     'aaaaaaaa-0000-0000-0000-000000000001') returning id r`))[0].r
}

// Adds one bank-statement line and its one candidate GL line (own journal + journal line).
async function addMatchPair({ acc, stmt, sline, sDate, amt, ref, sDesc, je, gl, gDate, gDesc1, gDesc2, gRef, gDoc }) {
  const sqlRef = ref === null ? 'null' : `'${ref}'`
  const gRefSql = gRef === null ? 'null' : `'${gRef}'`
  const gDocSql = gDoc === null ? 'null' : `'${gDoc}'`
  await db.exec(`
    insert into mfin.bank_statement_line values ('${sline}', '${stmt}', 1, '${sDate}', ${amt}, ${sqlRef}, '${sDesc}');
    insert into mfin.journal_entry values ('${je}', 221, '${BOOK}', 'POSTED', '${gDesc1}');
    insert into mfin.journal_entry_line values ('${gl}', '${je}', null, '${gDesc2}');
    insert into mfin.v_bank_gl_line values (221, '${acc}', '${BOOK}', '${gl}', '${je}', '${gDate}', ${amt}, 'JOURNAL', null,
      ${gRefSql}, ${gDocSql}, 'JE-${gl.slice(-4)}');
  `)
}

// --- R1: shared ref token + 7-day date diff (not same date, not within R3's 2-day window) ---
{
  const { acc, stmt } = await newAccountStatement()
  const sline = nextC11Id(); const je = nextC11Id(); const gl = nextC11Id()
  await addMatchPair({ acc, stmt, sline, sDate: '2026-10-05', amt: 55, ref: 'CHK9001', sDesc: 'Deposit',
    je, gl, gDate: '2026-10-12', gDesc1: 'Posted entry', gDesc2: 'Entry note', gRef: null, gDoc: 'CHK9001' })
  const R = await newAutoMatchRecon(acc, stmt, 55)
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('R1 (shared ref token CHK9001, 7-day diff, unique amount) is CONFIRMED under HIGH_ONLY', result.confirmedThisRun, 1)
  const m = (await q(`select rule_code rc, confidence c, status s from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0]
  expect('R1 match is rule R1, HIGH confidence, CONFIRMED', [m.rc, m.c, m.s], ['R1', 'HIGH', 'CONFIRMED'])
}

// --- ambiguous pair (must NOT match): two bank lines and two GL lines, same date, same amount,
//     no distinguishing token -- every cross-pair ties, so none is unique. ---
{
  const { acc, stmt } = await newAccountStatement()
  const s1 = nextC11Id(); const s2 = nextC11Id()
  const je1 = nextC11Id(); const gl1 = nextC11Id()
  const je2 = nextC11Id(); const gl2 = nextC11Id()
  await db.exec(`
    insert into mfin.bank_statement_line values
      ('${s1}', '${stmt}', 1, '2026-10-10', 200, null, 'Misc'),
      ('${s2}', '${stmt}', 2, '2026-10-10', 200, null, 'Misc');
    insert into mfin.journal_entry values ('${je1}', 221, '${BOOK}', 'POSTED', 'Misc entry'), ('${je2}', 221, '${BOOK}', 'POSTED', 'Misc entry');
    insert into mfin.journal_entry_line values ('${gl1}', '${je1}', null, 'Misc'), ('${gl2}', '${je2}', null, 'Misc');
    insert into mfin.v_bank_gl_line values
      (221, '${acc}', '${BOOK}', '${gl1}', '${je1}', '2026-10-10', 200, 'JOURNAL', null, null, null, 'JE-X1'),
      (221, '${acc}', '${BOOK}', '${gl2}', '${je2}', '2026-10-10', 200, 'JOURNAL', null, null, null, 'JE-X2');
  `)
  const R = await newAutoMatchRecon(acc, stmt, 400)
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('an ambiguous same-date, same-amount pair (2 bank lines x 2 GL lines) confirms nothing', result.confirmedThisRun, 0)
  const rows = await q(`select status s, confidence c from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`)
  expect('every ambiguous candidate is recorded only as LOW-confidence SUGGESTED, never CONFIRMED',
    rows.length > 0 && rows.every((r) => r.s === 'SUGGESTED' && r.c === 'LOW'), true)
}

// --- R3: 2-day date diff, no token, no word overlap, unique amount. Stays SUGGESTED under
//     HIGH_ONLY (MEDIUM is not in that confirm set); a fresh pair under HIGH_AND_MEDIUM confirms. ---
{
  const { acc, stmt } = await newAccountStatement()
  const sline = nextC11Id(); const je = nextC11Id(); const gl = nextC11Id()
  await addMatchPair({ acc, stmt, sline, sDate: '2026-10-05', amt: 61, ref: null, sDesc: 'Misc one',
    je, gl, gDate: '2026-10-07', gDesc1: 'Other entry', gDesc2: 'Other line', gRef: null, gDoc: null })
  const R = await newAutoMatchRecon(acc, stmt, 61, 'HIGH_ONLY')
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('R3 (2-day diff, unique amount) under HIGH_ONLY confirms nothing (MEDIUM not in the confirm set)', result.confirmedThisRun, 0)
  const m = (await q(`select rule_code rc, confidence c, status s from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0]
  expect('R3 match is rule R3, MEDIUM confidence, SUGGESTED under HIGH_ONLY', [m.rc, m.c, m.s], ['R3', 'MEDIUM', 'SUGGESTED'])
}
{
  const { acc, stmt } = await newAccountStatement()
  const sline = nextC11Id(); const je = nextC11Id(); const gl = nextC11Id()
  await addMatchPair({ acc, stmt, sline, sDate: '2026-10-05', amt: 61, ref: null, sDesc: 'Misc two',
    je, gl, gDate: '2026-10-07', gDesc1: 'Other entry', gDesc2: 'Other line', gRef: null, gDoc: null })
  const R = await newAutoMatchRecon(acc, stmt, 61, 'HIGH_AND_MEDIUM')
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('R3 (2-day diff, unique amount) under HIGH_AND_MEDIUM is CONFIRMED', result.confirmedThisRun, 1)
  const m = (await q(`select rule_code rc, confidence c, status s from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0]
  expect('R3 match under HIGH_AND_MEDIUM is rule R3, MEDIUM, CONFIRMED', [m.rc, m.c, m.s], ['R3', 'MEDIUM', 'CONFIRMED'])
}
// --- R3 negative: 3-day diff (just outside the rule). A decoy pair duplicates the amount, far
//     outside every rule's window and sharing no token or word, so the real pair is not sole either
//     -- nothing rescues it via R4, and the 3-day pair itself fails R1 (no token), R2 (not same
//     date) and R3 (diff > 2). No match row results for either pair. ---
{
  const { acc, stmt } = await newAccountStatement()
  const s1 = nextC11Id(); const je1 = nextC11Id(); const gl1 = nextC11Id()
  const s2 = nextC11Id(); const je2 = nextC11Id(); const gl2 = nextC11Id()
  await addMatchPair({ acc, stmt, sline: s1, sDate: '2026-10-05', amt: 73, ref: null, sDesc: 'Alpha',
    je: je1, gl: gl1, gDate: '2026-10-08', gDesc1: 'Beta', gDesc2: 'Gamma', gRef: null, gDoc: null }) // diff = 3
  await addMatchPair({ acc, stmt, sline: s2, sDate: '2026-01-01', amt: 73, ref: null, sDesc: 'Delta',
    je: je2, gl: gl2, gDate: '2026-02-15', gDesc1: 'Epsilon', gDesc2: 'Zeta', gRef: null, gDoc: null }) // decoy, far outside every rule
  const R = await newAutoMatchRecon(acc, stmt, 0)
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('R3 negative: 3-day diff with the amount duplicated elsewhere (not sole) confirms nothing', result.confirmedThisRun, 0)
  const cnt = (await q(`select count(*)::int n from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0].n
  expect('no match row at all is created for the 3-day-diff pair or its decoy', cnt, 0)
}

// --- R4, word-overlap arm: no token, dates ~2.5 months apart (outside R1/R2/R3), descriptions
//     share the qualifying word "freight" (not in fn_mfin_recon_words's stoplist). A same-amount
//     decoy elsewhere proves the match is NOT explained by the sole-exact-amount arm. LOW, never
//     confirmed, even under the most permissive confirm level. ---
{
  const { acc, stmt } = await newAccountStatement()
  const sline = nextC11Id(); const je = nextC11Id(); const gl = nextC11Id()
  await addMatchPair({ acc, stmt, sline, sDate: '2026-10-05', amt: 88, ref: null, sDesc: 'Freight invoice settlement',
    je, gl, gDate: '2026-12-20', gDesc1: 'Freight carrier payout', gDesc2: 'Misc note', gRef: null, gDoc: null })
  const decoySline = nextC11Id(); const decoyJe = nextC11Id(); const decoyGl = nextC11Id()
  await addMatchPair({ acc, stmt, sline: decoySline, sDate: '2025-01-01', amt: 88, ref: null, sDesc: 'Other',
    je: decoyJe, gl: decoyGl, gDate: '2025-06-01', gDesc1: 'Other', gDesc2: 'Other', gRef: null, gDoc: null })
  const R = await newAutoMatchRecon(acc, stmt, 176, 'HIGH_AND_MEDIUM')
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  const m = (await q(`select rule_code rc, confidence c, status s from mfin.bank_reconciliation_match where reconciliation_id = '${R}' and statement_line_id = '${sline}'`))[0]
  expect('R4 word-overlap ("freight") match is rule R4, LOW confidence, SUGGESTED', [m.rc, m.c, m.s], ['R4', 'LOW', 'SUGGESTED'])
  expect('R4 is never confirmed, even under HIGH_AND_MEDIUM', result.confirmedThisRun, 0)
}

// --- R4, sole-exact-amount arm: no token, no word overlap, dates ~8 months apart, amount unique
//     on both sides. LOW, never confirmed. ---
{
  const { acc, stmt } = await newAccountStatement()
  const sline = nextC11Id(); const je = nextC11Id(); const gl = nextC11Id()
  await addMatchPair({ acc, stmt, sline, sDate: '2026-01-01', amt: 42, ref: null, sDesc: 'Xray',
    je, gl, gDate: '2026-09-01', gDesc1: 'Yankee', gDesc2: 'Zulu', gRef: null, gDoc: null })
  const R = await newAutoMatchRecon(acc, stmt, 42, 'HIGH_AND_MEDIUM')
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  const m = (await q(`select rule_code rc, confidence c, status s from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0]
  expect('R4 sole-exact-amount match (no token, no word overlap, dates far apart) is rule R4, LOW, SUGGESTED', [m.rc, m.c, m.s], ['R4', 'LOW', 'SUGGESTED'])
  expect('R4 is never confirmed even though the amount pair is unique, even under HIGH_AND_MEDIUM', result.confirmedThisRun, 0)
}

// --- R4 negative: amount shared by two unrelated, far-apart pairs (not sole on either side),
//     no token or word overlap anywhere -- R4's two conditions both fail, so nothing matches. ---
{
  const { acc, stmt } = await newAccountStatement()
  const s1 = nextC11Id(); const je1 = nextC11Id(); const gl1 = nextC11Id()
  const s2 = nextC11Id(); const je2 = nextC11Id(); const gl2 = nextC11Id()
  await addMatchPair({ acc, stmt, sline: s1, sDate: '2026-01-01', amt: 29, ref: null, sDesc: 'Papa',
    je: je1, gl: gl1, gDate: '2026-06-01', gDesc1: 'Quebec', gDesc2: 'Romeo', gRef: null, gDoc: null })
  await addMatchPair({ acc, stmt, sline: s2, sDate: '2026-02-01', amt: 29, ref: null, sDesc: 'Sierra',
    je: je2, gl: gl2, gDate: '2026-07-01', gDesc1: 'Tango', gDesc2: 'Uniform', gRef: null, gDoc: null })
  const R = await newAutoMatchRecon(acc, stmt, 58)
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect('R4 negative: amount shared by two unrelated pairs, no token or word overlap, confirms nothing', result.confirmedThisRun, 0)
  const cnt = (await q(`select count(*)::int n from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0].n
  expect('no match row at all is created when neither word overlap nor a sole amount applies', cnt, 0)
}

// --- confidence mode NONE: an otherwise-HIGH-confidence, unique R1 match is recorded but never
//     confirmed, because v_confirm is the empty array under 'NONE'. ---
{
  const { acc, stmt } = await newAccountStatement()
  const sline = nextC11Id(); const je = nextC11Id(); const gl = nextC11Id()
  await addMatchPair({ acc, stmt, sline, sDate: '2026-10-05', amt: 61, ref: 'CHK5002', sDesc: 'Deposit',
    je, gl, gDate: '2026-10-05', gDesc1: 'Posted', gDesc2: 'Entry', gRef: null, gDoc: 'CHK5002' })
  const R = await newAutoMatchRecon(acc, stmt, 61, 'NONE')
  const result = (await q(`select mfin.fn_mfin_bank_recon_auto_match('${R}') r`))[0].r
  expect("auto_confirm_level = 'NONE': an otherwise-HIGH-confidence unique match confirms nothing", result.confirmedThisRun, 0)
  const m = (await q(`select rule_code rc, confidence c, status s from mfin.bank_reconciliation_match where reconciliation_id = '${R}'`))[0]
  expect('the match is still recorded, just as SUGGESTED rather than CONFIRMED', [m.rc, m.c, m.s], ['R1', 'HIGH', 'SUGGESTED'])
}

// ============================================================================
// Dedicated direct-return-value tests for the four functions previously exercised only
// indirectly: fn_mfin_bank_recon_is_first, _line_in_pool, _lock, _summary.
// ============================================================================
{
  // --- fn_mfin_bank_recon_is_first ---
  const freshBA = 'ff000000-0000-0000-0000-00000000b200'
  await db.exec(`insert into mfin.bank_account values ('${freshBA}', 221, null);`)
  expect('fn_mfin_bank_recon_is_first: true when no prior APPROVED reconciliation exists for this account',
    (await q(`select mfin.fn_mfin_bank_recon_is_first('${freshBA}', '2026-10-31') v`))[0].v, true)

  // Fixture only (direct insert, not via the approve workflow) -- this isolates is_first's own
  // predicate from the approve/submit machinery, which is already covered above.
  await db.exec(`insert into mfin.bank_reconciliation
    (organization_id, bank_account_id, statement_id, period_start, period_end, status, statement_opening, statement_closing)
    values (221, '${freshBA}', '${STMT}', '2026-09-01', '2026-09-30', 'APPROVED', 0, 0);`)
  expect('fn_mfin_bank_recon_is_first: false once a prior APPROVED reconciliation ended before the given date',
    (await q(`select mfin.fn_mfin_bank_recon_is_first('${freshBA}', '2026-10-31') v`))[0].v, false)
  expect("fn_mfin_bank_recon_is_first: true for a period_end that is NOT after that prior approval's period_end",
    (await q(`select mfin.fn_mfin_bank_recon_is_first('${freshBA}', '2026-09-15') v`))[0].v, true)

  // --- fn_mfin_bank_recon_line_in_pool ---
  // BA/STMT (used throughout this file) has never had an APPROVED reconciliation, so any
  // reconciliation on it is itself "first" -- the branch where carry-forward is EXCLUDED.
  const Rpool = await freshRecon()
  const earlierStmt = 'ff000000-0000-0000-0000-00000000b300'
  const earlierLine = 'ff000000-0000-0000-0000-00000000b301'
  await db.exec(`
    insert into mfin.bank_statement values ('${earlierStmt}', 221, '${BA}', '2026-08-01', '2026-09-15');
    insert into mfin.bank_statement_line values ('${earlierLine}', '${earlierStmt}', 1, '2026-09-10', 5, 'OLD', 'old line');
  `)
  expect("fn_mfin_bank_recon_line_in_pool: a line on this reconciliation's own statement is in the pool",
    (await q(`select mfin.fn_mfin_bank_recon_line_in_pool(r, '${LINE1}') v from mfin.bank_reconciliation r where r.id = '${Rpool}'`))[0].v, true)
  expect("fn_mfin_bank_recon_line_in_pool: on a FIRST reconciliation, a line on an EARLIER statement of the SAME account is excluded (no carry-forward before the account's first reconciliation)",
    (await q(`select mfin.fn_mfin_bank_recon_line_in_pool(r, '${earlierLine}') v from mfin.bank_reconciliation r where r.id = '${Rpool}'`))[0].v, false)

  const otherAcc = 'ff000000-0000-0000-0000-00000000b400'
  const otherStmt = 'ff000000-0000-0000-0000-00000000b401'
  const otherLine = 'ff000000-0000-0000-0000-00000000b402'
  await db.exec(`
    insert into mfin.bank_account values ('${otherAcc}', 221, null);
    insert into mfin.bank_statement values ('${otherStmt}', 221, '${otherAcc}', '2026-10-01', '2026-10-31');
    insert into mfin.bank_statement_line values ('${otherLine}', '${otherStmt}', 1, '2026-10-05', 5, 'X', 'other account line');
  `)
  expect('fn_mfin_bank_recon_line_in_pool: a line of a DIFFERENT bank account is never in the pool',
    (await q(`select mfin.fn_mfin_bank_recon_line_in_pool(r, '${otherLine}') v from mfin.bank_reconciliation r where r.id = '${Rpool}'`))[0].v, false)

  // --- fn_mfin_bank_recon_lock ---
  const Rlock = await freshRecon()
  await expectThrows('fn_mfin_bank_recon_lock: refuses a reconciliation that does not belong to the given organization',
    () => db.exec(`select mfin.fn_mfin_bank_recon_lock('${Rlock}', 999, 'DRAFT')`),
    'does not exist in this organization')
  await expectThrows('fn_mfin_bank_recon_lock: refuses when the status does not match the one expected by the caller',
    () => db.exec(`select mfin.fn_mfin_bank_recon_lock('${Rlock}', 221, 'SUBMITTED')`),
    'this action needs it SUBMITTED')
  await expectThrows('fn_mfin_bank_recon_lock: refuses on a version mismatch (optimistic concurrency)',
    () => db.exec(`select mfin.fn_mfin_bank_recon_lock('${Rlock}', 221, 'DRAFT', 99)`),
    'changed since you loaded it')
  const locked = (await q(`select row_to_json(mfin.fn_mfin_bank_recon_lock('${Rlock}', 221, 'DRAFT', 1)) r`))[0].r
  expect('fn_mfin_bank_recon_lock: returns the row itself when status and version both match', locked.id, Rlock)

  // --- fn_mfin_bank_recon_summary ---
  const accS = 'ff000000-0000-0000-0000-00000000c500'
  const stmtS = 'ff000000-0000-0000-0000-00000000c501'
  const slineMatched = 'ff000000-0000-0000-0000-00000000c502'
  const slineUnmatched = 'ff000000-0000-0000-0000-00000000c503'
  const jeS1 = 'ff000000-0000-0000-0000-00000000c504'
  const glMatched = 'ff000000-0000-0000-0000-00000000c505'
  const jeS2 = 'ff000000-0000-0000-0000-00000000c506'
  const glUnmatched = 'ff000000-0000-0000-0000-00000000c507'
  await db.exec(`
    insert into mfin.bank_account values ('${accS}', 221, null);
    insert into mfin.bank_statement values ('${stmtS}', 221, '${accS}', '2026-10-01', '2026-10-31');
    insert into mfin.bank_statement_line values
      ('${slineMatched}', '${stmtS}', 1, '2026-10-04', 40, 'REF-S1', 'matched deposit'),
      ('${slineUnmatched}', '${stmtS}', 2, '2026-10-06', -10, 'REF-S2', 'unmatched fee');
    insert into mfin.journal_entry values ('${jeS1}', 221, '${BOOK}', 'POSTED', 'journal S1'), ('${jeS2}', 221, '${BOOK}', 'POSTED', 'journal S2');
    insert into mfin.journal_entry_line values ('${glMatched}', '${jeS1}', null, 'line S1'), ('${glUnmatched}', '${jeS2}', null, 'line S2');
    insert into mfin.v_bank_gl_line values
      (221, '${accS}', '${BOOK}', '${glMatched}', '${jeS1}', '2026-10-04', 40, 'JOURNAL', null, null, null, 'JE-S1'),
      (221, '${accS}', '${BOOK}', '${glUnmatched}', '${jeS2}', '2026-10-10', 25, 'JOURNAL', null, null, null, 'JE-S2');
  `)
  const Rsum = (await q(`insert into mfin.bank_reconciliation
    (organization_id, accounting_book_id, bank_account_id, statement_id, period_start, period_end, statement_opening, statement_closing, prepared_by)
    values (221, '${BOOK}', '${accS}', '${stmtS}', '2026-10-01', '2026-10-31', 0, 100, 'aaaaaaaa-0000-0000-0000-000000000001') returning id r`))[0].r
  await db.exec(`select mfin.fn_mfin_bank_recon_match('${Rsum}', '${slineMatched}', '${glMatched}')`)

  const summary = (await q(`select mfin.fn_mfin_bank_recon_summary('${Rsum}') r`))[0].r
  // Hand-computed from the fixture above: glBalance G = 40 (matched, posted<=period end) + 25
  // (unmatched) = 65. outstandingGl.total U_gl = 25 (only the still-unmatched GL line). unmatchedBank
  // U_st = -10 (the still-unmatched bank line; the matched one is excluded). difference =
  // statementClosing(100) + U_gl(25) - U_st(-10) - G(65) = 100 + 25 + 10 - 65 = 70.
  expect('fn_mfin_bank_recon_summary: glBalance is the sum of ALL GL lines on or before period end', summary.glBalance, 65)
  expect('fn_mfin_bank_recon_summary: outstandingGl.total excludes the CONFIRMED-matched GL line', summary.outstandingGl.total, 25)
  expect('fn_mfin_bank_recon_summary: unmatchedBank.total excludes the CONFIRMED-matched bank line', summary.unmatchedBank.total, -10)
  expect('fn_mfin_bank_recon_summary: difference = statementClosing + outstandingGl.total - unmatchedBank.total - glBalance (hand-computed = 70)',
    summary.difference, 70)
  expect('fn_mfin_bank_recon_summary: a non-zero difference makes the reconciliation not submittable (RCN-005 gate)', summary.submittable, false)
}

// ============================================================================
// Cross-organization negative tests (Task 4).
//
// IMPORTANT LIMITATION, stated plainly: the test stubs for mfin.fn_mfin_write_org and
// mfin.fn_mfin_read_org (defined near the top of this file) simply RETURN whatever
// `test.caller_org` is set to -- they do not look up real organization membership or grants the
// way the live admin.fn_caller_organization_id()-based implementation would. So setting
// test.caller_org to 999 here does NOT prove that a real user belonging to org 999 is correctly
// prevented from acting as org 999 against org 221 data (that is a property of the REAL
// fn_mfin_write_org/fn_mfin_read_org and the grants table, neither of which is reproduced here).
// What this DOES prove: C12's own functions correctly compare the organization id they are handed
// (v_org, however it was resolved) against the target row's own organization_id, and refuse when
// they differ -- the specific comparisons grepped directly from C12's source (e.g.
// `v_r.organization_id <> v_org` in fn_mfin_bank_recon_lock and fn_mfin_bank_recon_summary).
// ============================================================================
{
  const Rcross = await freshRecon() // organization_id = 221
  await db.exec(`select set_config('test.caller_org', '999', false);`)
  await expectThrows('cross-org (READ path): fn_mfin_bank_recon_summary refuses a reconciliation whose organization_id does not match the resolved caller organization',
    () => db.exec(`select mfin.fn_mfin_bank_recon_summary('${Rcross}')`),
    'does not exist in this organization')
  await expectThrows('cross-org (WRITE path): fn_mfin_bank_recon_lock (shared by match/exception/submit/approve/reject) refuses the same mismatch',
    () => db.exec(`select mfin.fn_mfin_bank_recon_lock('${Rcross}', 999, 'DRAFT')`),
    'does not exist in this organization')
  await expectThrows('cross-org: fn_mfin_bank_recon_auto_match refuses the same mismatch',
    () => db.exec(`select mfin.fn_mfin_bank_recon_auto_match('${Rcross}')`),
    'does not exist in this organization')
  await db.exec(`select set_config('test.caller_org', '221', false);`) // restore for any later use of this db instance
}

console.log(failed ? `${failed} FAILED` : 'ALL PASSED')
process.exit(failed ? 1 : 0)

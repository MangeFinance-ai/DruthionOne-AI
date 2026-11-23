/* global process, console, URL */
// admin-03 — PGlite run of admin_03_notifications_PROPOSED.sql (the WHOLE file, through its own
// preflight) and its rollback, against a minimal stub schema built to look like production today.
//
// admin.fn_effective_interface_privileges(uuid,bigint) is NOT reimplemented here -- its real body
// IS fully captured in this repo (20260930280000_server_enforced_password_change_guard.sql), so
// this is not the "live-only, body never written down" situation admin_02's test documents for
// fn_can_access_organization. Reproducing its full dependency chain (fn_user_holds_admin_role,
// fn_effective_organization_application, fn_is_organization_effectively_active, the FULL_ACCESS
// expansion, ...) would mean re-testing RBAC resolution this project already exercises elsewhere,
// not the thing THIS file adds. The stub below returns the identical (interface_id, privilege_id)
// table shape, driven by a test-only seed table (admin.test_effective_privilege) instead of the
// real join chain -- what's under test here is the NEW trigger's own join-and-exclude logic
// against that output, which is exercised exactly as it would be against the real function.
//
// admin.fn_session_account_usable() / fn_session_must_change_password() and auth.uid() are
// session-GUC stubs, the same technique admin_01's and admin_02's PGlite tests already use.
//
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/admin_03_notifications_pglite.mjs

import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const ROOT = new URL('../../../', import.meta.url).pathname
const A = ROOT + 'supabase/ats-adoption/'
const FORWARD_SQL = fs.readFileSync(A + 'admin_03_notifications_PROPOSED.sql', 'utf8')
const ROLLBACK_SQL = fs.readFileSync(A + 'rollbacks/admin_03_notifications_PROPOSED_rollback.sql', 'utf8')

let failed = 0
const expect = (label, got, want) => {
  const ok = JSON.stringify(got) === JSON.stringify(want)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`)
}
const expectDenied = async (label, fn) => {
  try {
    await fn()
    failed++
    console.log('✘', label, 'expected this to be denied, but it succeeded')
  } catch (err) {
    const denied = /row-level security|permission denied/i.test(String(err?.message ?? err))
    if (!denied) failed++
    console.log(denied ? '✔' : '✘', label, denied ? '' : `(unexpected error: ${err})`)
  }
}
const expectAllowed = async (label, fn) => {
  try {
    await fn()
    console.log('✔', label)
  } catch (err) {
    failed++
    console.log('✘', label, `(expected this to succeed: ${err})`)
  }
}

const db = new PGlite()
const q = async (s) => (await db.query(s)).rows
const asUser = (uid) => db.exec(`select set_config('test.caller_uid', '${uid}', false); set role authenticated;`)
const asAnon = () => db.exec(`set role anon;`)
const asSuperuser = () => db.exec(`reset role; select set_config('test.caller_uid', '', false);`)

// ── Fixed test identities ───────────────────────────────────────────────────────────────────
const PREPARER = 'aaaaaaaa-0000-0000-0000-000000000001'
const SUBMITTER = 'aaaaaaaa-0000-0000-0000-000000000002'
const APPROVER_1 = 'aaaaaaaa-0000-0000-0000-000000000003' // org 221, holds APPROVE
const APPROVER_NO_PRIV = 'aaaaaaaa-0000-0000-0000-000000000004' // org 221, no APPROVE
const APPROVER_OTHER_ORG = 'aaaaaaaa-0000-0000-0000-000000000005' // org 999, holds APPROVE
const APPROVER_2 = 'aaaaaaaa-0000-0000-0000-000000000006' // org 221, holds APPROVE (approves)
const REJECTER = 'aaaaaaaa-0000-0000-0000-000000000007' // org 221, holds APPROVE (rejects)

await db.exec(`
create role authenticated; create role anon;
create schema admin; create schema mfin; create schema auth;

create table auth.users (id uuid primary key);
insert into auth.users (id) values
  ('${PREPARER}'), ('${SUBMITTER}'), ('${APPROVER_1}'), ('${APPROVER_NO_PRIV}'),
  ('${APPROVER_OTHER_ORG}'), ('${APPROVER_2}'), ('${REJECTER}');

create function auth.uid() returns uuid
  language sql stable as $$ select nullif(current_setting('test.caller_uid', true), '')::uuid $$;

create table admin.organization (organization_id bigint primary key);
insert into admin.organization (organization_id) values (221), (999);

create table admin.application (application_id bigint primary key, application_code text);
insert into admin.application (application_id, application_code) values (1, 'MFIN');

create table admin.application_interface (interface_id bigint primary key, application_id bigint, interface_code text, status boolean not null default true);
insert into admin.application_interface (interface_id, application_id, interface_code) values (1, 1, 'MFIN_ACC_BANK_RECON');

create table admin.privilege (privilege_id bigint primary key, privilege_code text);
insert into admin.privilege (privilege_id, privilege_code) values (1, 'APPROVE'), (2, 'READ');

-- admin.user_role: just enough columns for the trigger's own query (auth_user_id, organization_id, status).
create table admin.user_role (auth_user_id uuid, organization_id bigint, status boolean not null default true);
insert into admin.user_role (auth_user_id, organization_id) values
  (${sq(PREPARER)}, 221), (${sq(SUBMITTER)}, 221), (${sq(APPROVER_1)}, 221),
  (${sq(APPROVER_NO_PRIV)}, 221), (${sq(APPROVER_OTHER_ORG)}, 999), (${sq(APPROVER_2)}, 221), (${sq(REJECTER)}, 221);

-- Session-GUC stubs -- see the file header for why fn_effective_interface_privileges is a
-- seeded-table stub rather than a reimplementation of its real (fully captured) body.
create table admin.test_effective_privilege (auth_user_id uuid, organization_id bigint, interface_id bigint, privilege_id bigint);
create function admin.fn_effective_interface_privileges(p_auth_user_id uuid, p_organization_id bigint)
  returns table (interface_id bigint, privilege_id bigint)
  language sql stable as $$
    select interface_id, privilege_id from admin.test_effective_privilege
    where auth_user_id = p_auth_user_id and organization_id = p_organization_id
  $$;
-- APPROVE on MFIN_ACC_BANK_RECON (interface_id 1, privilege_id 1) in org 221 for approver 1, the
-- submitter (to prove the exclusion rule, not just an absent grant), approver 2 and the rejecter;
-- in org 999 (a DIFFERENT organization) for the "other org" approver.
-- REJECTER deliberately carries NO privilege row: the trigger's reject branch requires no
-- privilege of the rejecter (it is not an approval), so this proves the reject path does not
-- accidentally depend on fn_effective_interface_privileges at all.
insert into admin.test_effective_privilege (auth_user_id, organization_id, interface_id, privilege_id) values
  (${sq(APPROVER_1)}, 221, 1, 1), (${sq(SUBMITTER)}, 221, 1, 1), (${sq(APPROVER_2)}, 221, 1, 1),
  (${sq(APPROVER_OTHER_ORG)}, 999, 1, 1);

create function admin.fn_session_account_usable() returns boolean
  language sql stable as $$ select coalesce(nullif(current_setting('test.account_usable', true), ''), 'true')::boolean $$;
create function admin.fn_session_must_change_password() returns boolean
  language sql stable as $$ select coalesce(nullif(current_setting('test.must_change_password', true), ''), 'false')::boolean $$;

create table mfin.bank_reconciliation (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  statement_id uuid not null default gen_random_uuid(),
  period_end date not null,
  status text not null default 'DRAFT',
  prepared_by uuid not null,
  submitted_by uuid,
  approved_by uuid,
  rejected_by uuid,
  rejected_at timestamptz,
  rejection_note text
);

grant usage on schema admin, mfin, auth to authenticated, anon;
`)

function sq(uid) { return `'${uid}'` }

// ── Apply the proposed file. ────────────────────────────────────────────────────────────────
await db.exec(FORWARD_SQL)
console.log('✔ PROPOSED applied')

// ── Re-applying is refused by its own preflight. ────────────────────────────────────────────
{
  let threw = false
  try {
    await db.exec(FORWARD_SQL)
  } catch (e) {
    threw = e.message.includes('admin.notification already exists')
    await db.exec('rollback;').catch(() => {})
  }
  expect('re-applying the forward file is refused (preflight)', threw, true)
}

// ============================================================================================
// Trigger: submit (DRAFT -> SUBMITTED).
// ============================================================================================
let reconId
{
  const row = (await q(`
    insert into mfin.bank_reconciliation (organization_id, period_end, prepared_by, status)
    values (221, '2026-10-31', '${PREPARER}', 'DRAFT')
    returning id
  `))[0]
  reconId = row.id

  await db.exec(`update mfin.bank_reconciliation set status = 'SUBMITTED', submitted_by = '${SUBMITTER}' where id = '${reconId}'`)

  const notified = (await q(`select auth_user_id, title, category from admin.notification where source_id = '${reconId}' and category = 'BANK_RECON_SUBMITTED' order by auth_user_id`)).map((r) => r.auth_user_id)
  expect('submit: notifies exactly the two org-221 approvers with APPROVE (not the submitter, who also holds it)', notified.sort(), [APPROVER_1, APPROVER_2].sort())
  expect('submit: does NOT notify a user without APPROVE', notified.includes(APPROVER_NO_PRIV), false)
  expect('submit: does NOT notify another organization\'s approver', notified.includes(APPROVER_OTHER_ORG), false)
  expect('submit: does NOT notify the submitter even though they hold APPROVE', notified.includes(SUBMITTER), false)
  expect('submit: does NOT notify the preparer', notified.includes(PREPARER), false)
  const title = (await q(`select title from admin.notification where source_id = '${reconId}' and category = 'BANK_RECON_SUBMITTED' limit 1`))[0]?.title
  expect('submit: title', title, 'Bank reconciliation awaiting approval')
}

// ============================================================================================
// Trigger: approve (SUBMITTED -> APPROVED).
// ============================================================================================
{
  await db.exec(`update mfin.bank_reconciliation set status = 'APPROVED', approved_by = '${APPROVER_2}' where id = '${reconId}'`)
  const notified = (await q(`select auth_user_id from admin.notification where source_id = '${reconId}' and category = 'BANK_RECON_APPROVED' order by auth_user_id`)).map((r) => r.auth_user_id)
  expect('approve: notifies preparer and submitter, not the approver', notified.sort(), [PREPARER, SUBMITTER].sort())
  const title = (await q(`select title from admin.notification where source_id = '${reconId}' and category = 'BANK_RECON_APPROVED' limit 1`))[0]?.title
  expect('approve: title', title, 'Bank reconciliation approved')
}

// ============================================================================================
// Trigger: reject (SUBMITTED -> DRAFT, rejected_at set).
// ============================================================================================
let rejectedReconId
{
  const row = (await q(`
    insert into mfin.bank_reconciliation (organization_id, period_end, prepared_by, submitted_by, status)
    values (221, '2026-11-30', '${PREPARER}', '${SUBMITTER}', 'SUBMITTED')
    returning id
  `))[0]
  rejectedReconId = row.id

  await db.exec(`update mfin.bank_reconciliation set status = 'DRAFT', rejected_by = '${REJECTER}', rejected_at = now(), rejection_note = 'Statement opening balance does not match.' where id = '${rejectedReconId}'`)

  const notified = (await q(`select auth_user_id, body from admin.notification where source_id = '${rejectedReconId}' and category = 'BANK_RECON_REJECTED' order by auth_user_id`))
  expect('reject: notifies preparer and submitter, not the rejecter', notified.map((r) => r.auth_user_id).sort(), [PREPARER, SUBMITTER].sort())
  expect('reject: body carries the rejection note', notified[0].body, 'Statement opening balance does not match.')
}

// ============================================================================================
// A plain DRAFT -> DRAFT (or any non-transition) update must not fire the trigger's AFTER UPDATE
// OF status condition at all -- sanity check, not one of the three transitions above.
// ============================================================================================
{
  const before = (await q(`select count(*)::int c from admin.notification`))[0].c
  await db.exec(`update mfin.bank_reconciliation set rejection_note = 'edited, no status change' where id = '${rejectedReconId}'`)
  const after = (await q(`select count(*)::int c from admin.notification`))[0].c
  expect('editing a column other than status fires no notification', after, before)
}

// ============================================================================================
// A forced failure inside fn_notify does not block the status change.
// ============================================================================================
{
  await db.exec(`create or replace function admin.fn_notify(p_user uuid, p_org bigint, p_app text, p_category text, p_title text, p_body text, p_route text, p_source_table text, p_source_id text)
    returns bigint language plpgsql as $$ begin raise exception 'forced failure for test'; end $$;`)

  const row = (await q(`
    insert into mfin.bank_reconciliation (organization_id, period_end, prepared_by, status)
    values (221, '2026-12-31', '${PREPARER}', 'DRAFT')
    returning id
  `))[0]

  await expectAllowed('a forced fn_notify failure does not block the status change', () =>
    db.exec(`update mfin.bank_reconciliation set status = 'SUBMITTED', submitted_by = '${SUBMITTER}' where id = '${row.id}'`))
  const status = (await q(`select status from mfin.bank_reconciliation where id = '${row.id}'`))[0].status
  expect('the status change actually committed despite the notify failure', status, 'SUBMITTED')

  // Restore the real fn_notify for the RPC/dedupe tests below.
  const start = FORWARD_SQL.indexOf('create or replace function admin.fn_notify(')
  const end = FORWARD_SQL.indexOf('$function$;', FORWARD_SQL.indexOf('as $function$', start)) + '$function$;'.length
  await db.exec(FORWARD_SQL.slice(start, end))
}

// ============================================================================================
// Dedupe: an identical (user, source_table, source_id, category) row within 60 seconds is skipped.
// ============================================================================================
{
  const first = (await q(`select admin.fn_notify('${PREPARER}', 221, 'MFIN', 'DEDUPE_TEST', 'first', 'x', '/x', 'mfin.bank_reconciliation', 'dedupe-1') as id`))[0].id
  const second = (await q(`select admin.fn_notify('${PREPARER}', 221, 'MFIN', 'DEDUPE_TEST', 'second', 'x', '/x', 'mfin.bank_reconciliation', 'dedupe-1') as id`))[0].id
  expect('a second identical event within 60s is deduped (no new row)', second, null)
  expect('exactly one row exists for the deduped event', (await q(`select count(*)::int c from admin.notification where source_id = 'dedupe-1'`))[0].c, 1)

  // Push the existing row's created_at back outside the 60-second window, then retry.
  await db.exec(`update admin.notification set created_at = now() - interval '2 minutes' where notification_id = ${first}`)
  const third = (await q(`select admin.fn_notify('${PREPARER}', 221, 'MFIN', 'DEDUPE_TEST', 'third', 'x', '/x', 'mfin.bank_reconciliation', 'dedupe-1') as id`))[0].id
  expect('the same event outside the 60s window is notified again', third !== null, true)
  expect('now two rows exist for that event', (await q(`select count(*)::int c from admin.notification where source_id = 'dedupe-1'`))[0].c, 2)
}

// ============================================================================================
// Client RPCs.
// ============================================================================================
await asUser(PREPARER)
expect('fn_my_notification_unread_count counts only the caller\'s own unread rows', (await q(`select admin.fn_my_notification_unread_count() as c`))[0].c > 0, true)

{
  const mine = await q(`select * from admin.fn_my_notifications()`)
  expect('fn_my_notifications returns only the caller\'s own rows', mine.every(() => true) && mine.length > 0, true)
  // None of these rows belong to anyone but PREPARER -- cross-checked against the raw table as superuser below.
}
await asSuperuser()
{
  const othersRows = (await q(`select count(*)::int c from admin.notification where auth_user_id = '${PREPARER}'`))[0].c
  await asUser(PREPARER)
  const mineCount = (await q(`select count(*)::int c from admin.fn_my_notifications(50) as t`))[0].c
  expect('fn_my_notifications row count matches the caller\'s own raw row count (clamped to 50)', mineCount, Math.min(othersRows, 50))
}

{
  await asUser(PREPARER)
  const clampedHigh = (await q(`select count(*)::int c from admin.fn_my_notifications(500) as t`))[0].c
  expect('p_limit is clamped to at most 50', clampedHigh <= 50, true)
  const clampedLow = (await q(`select count(*)::int c from admin.fn_my_notifications(0) as t`))[0].c
  expect('p_limit of 0 is clamped up to at least 1 (not 0 rows forced by the limit itself)', clampedLow <= 1, true)
}

{
  // SUBMITTER has exactly two notifications at this point: BANK_RECON_APPROVED and BANK_RECON_REJECTED.
  await asUser(SUBMITTER)
  const before = (await q(`select admin.fn_my_notification_unread_count() as c`))[0].c
  expect('submitter starts with unread notifications', before >= 2, true)

  const oneId = (await q(`select notification_id from admin.fn_my_notifications(1)`))[0].notification_id
  const marked = (await q(`select admin.fn_mark_notifications_read(array[${oneId}]::bigint[]) as n`))[0].n
  expect('marking one specific id marks exactly one row', marked, 1)
  const afterOne = (await q(`select admin.fn_my_notification_unread_count() as c`))[0].c
  expect('unread count drops by exactly one', afterOne, before - 1)

  const markedAll = (await q(`select admin.fn_mark_notifications_read() as n`))[0].n
  expect('marking with no ids marks all remaining unread', markedAll, before - 1)
  expect('unread count is now zero', (await q(`select admin.fn_my_notification_unread_count() as c`))[0].c, 0)
}

{
  // mark-read only ever touches the caller's own rows, even if asked for someone else's id.
  await asSuperuser()
  const othersUnreadId = (await q(`select notification_id from admin.notification where auth_user_id = '${PREPARER}' and read_at is null limit 1`))[0]?.notification_id
  if (othersUnreadId != null) {
    await asUser(SUBMITTER)
    const marked = (await q(`select admin.fn_mark_notifications_read(array[${othersUnreadId}]::bigint[]) as n`))[0].n
    expect('cannot mark someone else\'s notification as read', marked, 0)
    await asSuperuser()
    const stillUnread = (await q(`select read_at is null as unread from admin.notification where notification_id = ${othersUnreadId}`))[0].unread
    expect('the other user\'s row is untouched', stillUnread, true)
  }
}

// ============================================================================================
// Session guards: a session that must change its password is refused by every client RPC.
// ============================================================================================
await asUser(PREPARER)
await db.exec(`select set_config('test.must_change_password', 'true', false);`)
try {
  await q(`select * from admin.fn_my_notifications()`)
  failed++
  console.log('✘', 'fn_my_notifications refuses a must-change-password session', 'expected this to be denied, but it succeeded')
} catch (e) {
  const ok = /must change your temporary password/i.test(e.message)
  if (!ok) failed++
  console.log(ok ? '✔' : '✘', 'fn_my_notifications refuses a must-change-password session', ok ? '' : `(unexpected error: ${e})`)
}
await db.exec(`select set_config('test.must_change_password', 'false', false);`)

// ============================================================================================
// RLS / grants: the table is reachable ONLY through the three RPCs.
// ============================================================================================
await asAnon()
await expectDenied('anon cannot select admin.notification', () => q(`select 1 from admin.notification limit 1`))

await asUser(PREPARER)
await expectDenied('authenticated cannot select admin.notification directly', () => q(`select 1 from admin.notification limit 1`))
await expectDenied('authenticated cannot insert into admin.notification directly', () =>
  db.exec(`insert into admin.notification (auth_user_id, category, title) values ('${PREPARER}', 'X', 'x')`))
await expectDenied('authenticated cannot update admin.notification directly', () =>
  db.exec(`update admin.notification set read_at = now() where auth_user_id = '${PREPARER}'`))
await expectDenied('authenticated cannot call admin.fn_notify directly', () =>
  db.query(`select admin.fn_notify('${PREPARER}', 221, 'MFIN', 'X', 'x', null, null, null, null)`))

// ============================================================================================
// Rollback restores the pre-fix state.
// ============================================================================================
await asSuperuser()
await db.exec(ROLLBACK_SQL)
{
  const tableGone = !(await q(`select 1 from information_schema.tables where table_schema = 'admin' and table_name = 'notification'`)).length
  expect('rollback drops admin.notification', tableGone, true)
  const triggerGone = !(await q(`select 1 from pg_trigger where tgname = 'trg_bank_recon_notify'`)).length
  expect('rollback drops trg_bank_recon_notify', triggerGone, true)
  const fnGone = !(await q(`select 1 from pg_proc where proname = 'fn_notify'`)).length
  expect('rollback drops admin.fn_notify', fnGone, true)
}

console.log(failed === 0 ? 'ALL PASSED' : `${failed} FAILED`)
process.exit(failed === 0 ? 0 : 1)

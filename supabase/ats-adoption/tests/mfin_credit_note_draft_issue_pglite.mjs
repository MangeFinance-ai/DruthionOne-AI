/* global process, console, URL */
// Local PGlite test for 20261109100000_mfin_credit_note_draft_issue_PROPOSED.sql (and its rollback), against stand-ins that
// carry the same anchor text as the live functions. NOT run against any live database.
//   HARNESS=<folder holding node_modules/@electric-sql/pglite> node supabase/ats-adoption/tests/mfin_credit_note_draft_issue_pglite.mjs
import fs from 'fs'
const { PGlite } = await import((process.env.HARNESS || process.cwd()) + '/node_modules/@electric-sql/pglite/dist/index.js')
const A = new URL('../', import.meta.url).pathname
const FORWARD = fs.readFileSync(A + '20261109100000_mfin_credit_note_draft_issue_PROPOSED.sql', 'utf8')
const ROLLBACK = fs.readFileSync(A + 'rollbacks/20261109100000_mfin_credit_note_draft_issue_PROPOSED_rollback.sql', 'utf8')
let failed = 0
const expect = (label, got, want) => { const ok = JSON.stringify(got) === JSON.stringify(want); if (!ok) failed++; console.log(ok ? '✔' : '✘', label, ok ? '' : `got ${JSON.stringify(got)} want ${JSON.stringify(want)}`) }
const db = new PGlite()
const run = async (sql) => { try { await db.exec(sql); return null } catch (e) { try { await db.exec('rollback') } catch { /* none */ } return String(e.message) } }
const one = async (sql) => (await db.query(sql)).rows[0]

await db.exec(`
create role authenticated; create role anon; create schema admin; create schema mfin; create schema auth;
create table admin.session (k text primary key, v text);
insert into admin.session values ('uid', '00000000-0000-0000-0000-0000000000aa'), ('org', '7'), ('priv', 'yes'), ('pwd', 'no');
create function auth.uid() returns uuid language sql as $$ select v::uuid from admin.session where k = 'uid' $$;
create function admin.fn_caller_organization_id() returns bigint language sql as $$ select v::bigint from admin.session where k = 'org' $$;
create function admin.fn_session_must_change_password() returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'pwd' $$;
create function admin.fn_has_interface_privilege_in_org(bigint, text[], text) returns boolean language sql as $$ select v = 'yes' from admin.session where k = 'priv' $$;
create function mfin.fn_mfin_assert_payload_keys(jsonb, text[], text) returns void language plpgsql as $$ begin end $$;
create table mfin.ar_invoice (id uuid primary key, organization_id bigint, invoice_number text, total_txn_amount numeric, paid_txn_amount numeric default 0,
  credited_txn_amount numeric default 0, outstanding_txn_amount numeric, status_code text default 'POSTED', status text default 'ACTIVE');
create table mfin.ap_invoice (id uuid primary key, organization_id bigint, internal_document_number text, total_txn_amount numeric, paid_txn_amount numeric default 0,
  credited_txn_amount numeric default 0, outstanding_txn_amount numeric, status_code text default 'POSTED', status text default 'ACTIVE');
create table mfin.ar_credit_note (id uuid primary key, organization_id bigint, ar_invoice_id uuid, credit_note_number text, total_txn_amount numeric,
  status text default 'ACTIVE', status_code text default 'DRAFT', posted_journal_entry_id uuid);
create table mfin.ap_credit_note (id uuid primary key, organization_id bigint, ap_invoice_id uuid, credit_note_number text, total_txn_amount numeric,
  status text default 'ACTIVE', status_code text default 'DRAFT', posted_journal_entry_id uuid);
create table mfin.journal_entry (id uuid primary key default gen_random_uuid(), source_document_id uuid, reversal_of uuid);

-- Stand-ins carrying the live anchor text.
create function mfin.fn_mfin_recompute_ar_invoice_settlement(p_ar_invoice_id uuid) returns void language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_credited numeric; begin
  select coalesce(sum(cn.total_txn_amount), 0) into v_credited from mfin.ar_credit_note cn
  where cn.ar_invoice_id = p_ar_invoice_id and cn.status = 'ACTIVE' and cn.status_code <> 'VOID';
  update mfin.ar_invoice set credited_txn_amount = v_credited, outstanding_txn_amount = total_txn_amount - paid_txn_amount - v_credited where id = p_ar_invoice_id;
end $$;
create function mfin.fn_mfin_recompute_ap_invoice_settlement(p_ap_invoice_id uuid) returns void language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_credited numeric; begin
  select coalesce(sum(cn.total_txn_amount), 0) into v_credited from mfin.ap_credit_note cn
  where cn.ap_invoice_id = p_ap_invoice_id and cn.status = 'ACTIVE' and cn.status_code <> 'VOID';
  update mfin.ap_invoice set credited_txn_amount = v_credited, outstanding_txn_amount = total_txn_amount - paid_txn_amount - v_credited where id = p_ap_invoice_id;
end $$;
create function mfin.fn_mfin_post_credit_note(p_kind text, p_id uuid) returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare h record; v_je uuid; begin
  if p_kind = 'AR_CREDIT_NOTE' then select * into h from mfin.ar_credit_note where id = p_id; else select * into h from mfin.ap_credit_note where id = p_id; end if;
  if h.id is null then return null; end if;
  if h.posted_journal_entry_id is not null then return h.posted_journal_entry_id; end if;
  if h.status <> 'ACTIVE' or h.status_code = 'VOID' then return null; end if;
  insert into mfin.journal_entry (source_document_id) values (p_id) returning id into v_je;
  if p_kind = 'AR_CREDIT_NOTE' then update mfin.ar_credit_note set posted_journal_entry_id = v_je, status_code = 'POSTED' where id = p_id;
  else update mfin.ap_credit_note set posted_journal_entry_id = v_je, status_code = 'POSTED' where id = p_id; end if;
  return v_je;
end $$;
create function mfin.fn_mfin_post_credit_note_on_commit() returns trigger language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
begin perform mfin.fn_mfin_post_credit_note(tg_argv[0], new.id); return null; end $$;
create constraint trigger trg_mfin_post_ar_credit_note after insert on mfin.ar_credit_note deferrable initially deferred for each row execute function mfin.fn_mfin_post_credit_note_on_commit('AR_CREDIT_NOTE');
create constraint trigger trg_mfin_post_ap_credit_note after insert on mfin.ap_credit_note deferrable initially deferred for each row execute function mfin.fn_mfin_post_credit_note_on_commit('AP_CREDIT_NOTE');
create function mfin.fn_mfin_void_credit_note(p_payload jsonb) returns jsonb language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_kind text := upper(p_payload->>'kind'); v_id uuid := (p_payload->>'creditNoteId')::uuid; h record; begin
  if v_kind = 'AR' then select * into h from mfin.ar_credit_note where id = v_id; else select * into h from mfin.ap_credit_note where id = v_id; end if;
  if h.posted_journal_entry_id is null then
    perform mfin.fn_mfin_post_credit_note(v_kind || '_CREDIT_NOTE', v_id);
    if v_kind = 'AR' then select posted_journal_entry_id into h.posted_journal_entry_id from mfin.ar_credit_note where id = v_id;
    else select posted_journal_entry_id into h.posted_journal_entry_id from mfin.ap_credit_note where id = v_id; end if;
  end if;
  if h.posted_journal_entry_id is not null then insert into mfin.journal_entry (source_document_id, reversal_of) values (v_id, h.posted_journal_entry_id); end if;
  if v_kind = 'AR' then update mfin.ar_credit_note set status_code = 'VOID' where id = v_id; perform mfin.fn_mfin_recompute_ar_invoice_settlement(h.ar_invoice_id);
  else update mfin.ap_credit_note set status_code = 'VOID' where id = v_id; perform mfin.fn_mfin_recompute_ap_invoice_settlement(h.ap_invoice_id); end if;
  return '{}'::jsonb;
end $$;

insert into mfin.ar_invoice (id, organization_id, invoice_number, total_txn_amount, outstanding_txn_amount) values ('11111111-1111-4111-8111-111111111111', 7, 'INV-1', 1000, 1000);
insert into mfin.ap_invoice (id, organization_id, internal_document_number, total_txn_amount, outstanding_txn_amount) values ('22222222-2222-4222-8222-222222222222', 7, 'BILL-1', 500, 500);
`)
const INV = "'11111111-1111-4111-8111-111111111111'", BILL = "'22222222-2222-4222-8222-222222222222'"
const CN1 = 'aaaaaaaa-0000-4000-8000-000000000001', CN2 = 'aaaaaaaa-0000-4000-8000-000000000002', CN3 = 'aaaaaaaa-0000-4000-8000-000000000003', VC1 = 'bbbbbbbb-0000-4000-8000-000000000001'
const draft = (id, amount, inv = INV) => `begin; insert into mfin.ar_credit_note (id, organization_id, ar_invoice_id, credit_note_number, total_txn_amount) values ('${id}', 7, ${inv}, 'CN-${id.slice(-1)}', ${amount}); select mfin.fn_mfin_recompute_ar_invoice_settlement(${inv}); commit;`
const issue = (kind, id) => `select mfin.fn_mfin_issue_credit_note('{"kind":"${kind}","creditNoteId":"${id}"}'::jsonb)`
const journals = async () => (await one('select count(*)::int n from mfin.journal_entry')).n

await run(draft(CN1, 100))
expect('BEFORE: a saved credit note is posted at commit (the behaviour being changed)', (await one(`select status_code from mfin.ar_credit_note where id = '${CN1}'`)).status_code, 'POSTED')

await db.exec(FORWARD)
expect('second run refused by name', ((await run(FORWARD)) || '').includes('CREDIT_NOTE_ISSUE_ALREADY_APPLIED'), true)

await run(draft(CN2, 200))
expect('a new credit note stays DRAFT', (await one(`select status_code, posted_journal_entry_id from mfin.ar_credit_note where id = '${CN2}'`)), { status_code: 'DRAFT', posted_journal_entry_id: null })
expect('a draft does not reduce the invoice (only the posted 100 does)', Number((await one(`select outstanding_txn_amount o from mfin.ar_invoice where id = ${INV}`)).o), 900)
const before = await journals()
expect('issuing posts it', ((await run(`begin; ${issue('AR', CN2)}; commit;`)) ?? 'ok'), 'ok')
expect('…exactly one new journal', (await journals()) - before, 1)
expect('…and the invoice now counts it', Number((await one(`select outstanding_txn_amount o from mfin.ar_invoice where id = ${INV}`)).o), 700)
expect('issuing again is refused', ((await run(`begin; ${issue('AR', CN2)}; commit;`)) || '').includes('already issued'), true)
expect('…and posts nothing', (await journals()) - before, 1)

await run(draft(CN3, 900))
expect('issuing more than is outstanding is refused', ((await run(`begin; ${issue('AR', CN3)}; commit;`)) || '').includes('more than INV-1 still has outstanding'), true)
const j2 = await journals()
await run(`begin; select mfin.fn_mfin_void_credit_note('{"kind":"AR","creditNoteId":"${CN3}","voidDate":null,"reason":"x"}'::jsonb); commit;`)
expect('voiding a draft posts and reverses nothing', (await journals()) - j2, 0)
expect('…and marks it VOID', (await one(`select status_code from mfin.ar_credit_note where id = '${CN3}'`)).status_code, 'VOID')
expect('a void draft cannot be issued', ((await run(`begin; ${issue('AR', CN3)}; commit;`)) || '').includes('is void'), true)

await run(`begin; insert into mfin.ap_credit_note (id, organization_id, ap_invoice_id, credit_note_number, total_txn_amount) values ('${VC1}', 7, ${BILL}, 'VC-1', 50); commit;`)
await db.exec(`update admin.session set v = 'no' where k = 'priv'`)
expect('without the UPDATE privilege issuing is refused', ((await run(`begin; ${issue('AP', VC1)}; commit;`)) || '').includes('permission'), true)
await db.exec(`update admin.session set v = 'yes' where k = 'priv'; update admin.session set v = 'yes' where k = 'pwd'`)
expect('a session that must change its password is refused', ((await run(`begin; ${issue('AP', VC1)}; commit;`)) || '').includes('Password change required'), true)
await db.exec(`update admin.session set v = 'no' where k = 'pwd'; update admin.session set v = '8' where k = 'org'`)
expect('another organization cannot issue it', ((await run(`begin; ${issue('AP', VC1)}; commit;`)) || '').includes('does not exist in this organization'), true)
await db.exec(`update admin.session set v = '7' where k = 'org'`)
expect('a vendor credit issues the same way', ((await run(`begin; ${issue('AP', VC1)}; commit;`)) ?? 'ok'), 'ok')
expect('…and reduces the bill', Number((await one(`select outstanding_txn_amount o from mfin.ap_invoice where id = ${BILL}`)).o), 450)

await db.exec(ROLLBACK)
expect('rollback removes the issue function', (await one(`select to_regprocedure('mfin.fn_mfin_issue_credit_note(jsonb)') is null as gone`)).gone, true)
expect('rollback restores posting at commit', (await one(`select count(*)::int n from pg_trigger where tgname in ('trg_mfin_post_ar_credit_note','trg_mfin_post_ap_credit_note')`)).n, 2)
expect('rollback restores the settlement text', (await one(`select pg_get_functiondef('mfin.fn_mfin_recompute_ar_invoice_settlement(uuid)'::regprocedure) like '%status_code <> ''VOID''%' as ok`)).ok, true)
console.log(failed ? `\n${failed} FAILED` : '\nall passed')
process.exit(failed ? 1 : 0)

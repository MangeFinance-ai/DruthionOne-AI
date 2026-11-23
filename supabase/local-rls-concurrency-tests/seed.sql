-- Minimal local-only seed data for the three scripts in this directory.
-- Run once, as the postgres superuser, against a FRESH local Supabase stack
-- (supabase start; every file in supabase/migrations/ already applied).
--
-- ⚠️ UNVERIFIED. Written from the column names used in this repo's own fixture files
-- (supabase/ats-adoption/mfin_c8z_01_test_fixture_zappos221_PROPOSED.sql,
-- supabase/migrations/20261007170000_uuid_native_session_context.sql) and never run
-- against a live database. admin.organization / admin.user_context / admin.user_role's
-- exact columns have changed more than once in this repo's history (see the
-- 20261007* uuid-native migrations) -- re-check them against HEAD before running this.
--
-- All ids here are fixed, obviously-synthetic UUIDs/bigints local to this seed file;
-- they are not real production identifiers.

begin;

-- Two organizations: 221 (the legitimate tenant) and 999 (the attacker/outsider tenant).
-- Both numbers are already used as test-fixture org ids elsewhere in this repo
-- (e.g. mfin_c8z_01 uses 221, mfin_p7a_02 uses 180); 999 is new and unused elsewhere.
insert into admin.organization (organization_id, organization_name, status)
values (221, 'RLS Test Org 221', true), (999, 'RLS Test Org 999', true)
on conflict (organization_id) do nothing;

-- Two real auth.users rows (GoTrue's own table; a local stack has it from the start).
insert into auth.users (id, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
values
  ('11111111-1111-1111-1111-111111111221', 'org221.user@rls-test.local', crypt('not-a-real-password', gen_salt('bf')), now(), '{}', '{}'),
  ('99999999-9999-9999-9999-999999999999', 'org999.user@rls-test.local', crypt('not-a-real-password', gen_salt('bf')), now(), '{}', '{}')
on conflict (id) do nothing;

-- Each user's active organization (the session-context table auth.uid()-resolving
-- functions like admin.fn_caller_organization_id() read from).
insert into admin.user_context (auth_user_id, active_organization_id, active_application_id, updated_at)
values
  ('11111111-1111-1111-1111-111111111221', 221, (select application_id from admin.application where application_code = 'MFIN'), now()),
  ('99999999-9999-9999-9999-999999999999', 999, (select application_id from admin.application where application_code = 'MFIN'), now())
on conflict (auth_user_id) do update set active_organization_id = excluded.active_organization_id;

-- Org 221's user needs READ/UPDATE on MFIN_ACC_BANK_RECON to run submit/approve/auto_match;
-- the exact admin.user_role column list has moved around this repo's history -- confirm
-- against the live schema (\d admin.user_role) before relying on this INSERT as written.
insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, status)
select '11111111-1111-1111-1111-111111111221', r.role_id, 221,
       (select application_id from admin.application where application_code = 'MFIN'), true
from admin.role r where r.role_code = 'MFIN_ADMIN'
on conflict do nothing;

-- A second org-221 user, so the version-race script's two "sessions" are two distinct
-- real identities, not the same one racing itself.
insert into auth.users (id, email, encrypted_password, email_confirmed_at, raw_app_meta_data, raw_user_meta_data)
values ('11111111-1111-1111-1111-111111111222', 'org221.user2@rls-test.local', crypt('not-a-real-password', gen_salt('bf')), now(), '{}', '{}')
on conflict (id) do nothing;

insert into admin.user_context (auth_user_id, active_organization_id, active_application_id, updated_at)
values ('11111111-1111-1111-1111-111111111222', 221, (select application_id from admin.application where application_code = 'MFIN'), now())
on conflict (auth_user_id) do update set active_organization_id = excluded.active_organization_id;

insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, status)
select '11111111-1111-1111-1111-111111111222', r.role_id, 221,
       (select application_id from admin.application where application_code = 'MFIN'), true
from admin.role r where r.role_code = 'MFIN_ADMIN'
on conflict do nothing;

-- A bank account, statement, two lines, a matching GL posting, and one DRAFT reconciliation
-- on org 221 -- enough for auto_match to have something to confirm, and for submit/approve
-- to have a reconciliation to race on. Reuses the shape of
-- mfin_c8z_01_test_fixture_zappos221_PROPOSED.sql's fixture, with its own fixed ids so it
-- cannot collide with that file if both are ever applied to the same database.
insert into mfin.bank_account (id, organization_id, owner_type, account_code, account_holder_name, bank_name,
  account_number_enc, account_number_last4, number_fingerprint, account_type, currency_code, status, is_default, created_by, updated_by)
values ('99990000-0000-0000-0000-000000000001', 221, 'ORGANIZATION', 'RLSTEST-1010', 'RLS Concurrency Test (not a real account)',
  'TEST FIXTURE BANK', convert_to('TEST-FIXTURE', 'UTF8'), '0000', 'RLS-TEST-FIXTURE', 'CHECKING', 'INR', 'ACTIVE', true,
  '11111111-1111-1111-1111-111111111221', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

insert into mfin.bank_statement (id, organization_id, bank_account_id, period_from, period_to, opening_balance, closing_balance,
  source_file_name, line_count, status, imported_by, imported_at, created_by, updated_by)
values ('99990000-0000-0000-0000-000000000002', 221, '99990000-0000-0000-0000-000000000001', '2026-01-01', '2026-01-31',
  0, 100, 'RLS test fixture, no real file', 1, 'IMPORTED', '11111111-1111-1111-1111-111111111221', now(),
  '11111111-1111-1111-1111-111111111221', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

insert into mfin.bank_statement_line (id, organization_id, statement_id, bank_account_id, line_number, posting_date, description,
  reference, amount, direction, status, created_by, updated_by)
values ('99990000-0000-0000-0000-000000000011', 221, '99990000-0000-0000-0000-000000000002', '99990000-0000-0000-0000-000000000001',
  1, '2026-01-15', 'RLS test fixture deposit', 'RLS-REF-0001', 100, 'IN', 'UNMATCHED',
  '11111111-1111-1111-1111-111111111221', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

-- The DRAFT reconciliation the two concurrency scripts race on. statement_closing = 100
-- (matches the single line above) so a clean auto_match + submit has a real shot at
-- difference = 0.00, not a side issue unrelated to what's being tested.
insert into mfin.bank_reconciliation (id, organization_id, bank_account_id, statement_id, period_start, period_end,
  status, statement_opening, statement_closing, auto_confirm_level, prepared_by)
values ('99990000-0000-0000-0000-000000000099', 221, '99990000-0000-0000-0000-000000000001', '99990000-0000-0000-0000-000000000002',
  '2026-01-01', '2026-01-31', 'DRAFT', 0, 100, 'NONE', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

-- A second, independent bank account/statement/line/reconciliation, used only by
-- 03_concurrent_auto_match_no_double_confirm.mjs -- kept entirely separate from the
-- 02 script's reconciliation above, since 02 submits its reconciliation (DRAFT -> SUBMITTED)
-- and fn_mfin_bank_recon_auto_match requires DRAFT. This one also has a matching GL
-- posting (same date, same amount as the bank line) so auto_match's rule R2 has a real
-- pair to confirm, which is the point of the double-confirm race.
insert into mfin.bank_account (id, organization_id, owner_type, account_code, account_holder_name, bank_name,
  account_number_enc, account_number_last4, number_fingerprint, account_type, currency_code, status, is_default, created_by, updated_by)
values ('99990000-0000-0000-0000-000000000101', 221, 'ORGANIZATION', 'RLSTEST-1010-AM', 'RLS Concurrency Test — auto_match (not a real account)',
  'TEST FIXTURE BANK', convert_to('TEST-FIXTURE-AM', 'UTF8'), '0001', 'RLS-TEST-FIXTURE-AM', 'CHECKING', 'INR', 'ACTIVE', true,
  '11111111-1111-1111-1111-111111111221', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

insert into mfin.bank_statement (id, organization_id, bank_account_id, period_from, period_to, opening_balance, closing_balance,
  source_file_name, line_count, status, imported_by, imported_at, created_by, updated_by)
values ('99990000-0000-0000-0000-000000000102', 221, '99990000-0000-0000-0000-000000000101', '2026-01-01', '2026-01-31',
  0, 100, 'RLS test fixture, no real file', 1, 'IMPORTED', '11111111-1111-1111-1111-111111111221', now(),
  '11111111-1111-1111-1111-111111111221', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

insert into mfin.bank_statement_line (id, organization_id, statement_id, bank_account_id, line_number, posting_date, description,
  reference, amount, direction, status, created_by, updated_by)
values ('99990000-0000-0000-0000-000000000111', 221, '99990000-0000-0000-0000-000000000102', '99990000-0000-0000-0000-000000000101',
  1, '2026-01-15', 'RLS test fixture deposit (auto_match)', 'RLS-REF-AM-0001', 100, 'IN', 'UNMATCHED',
  '11111111-1111-1111-1111-111111111221', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

insert into mfin.bank_reconciliation (id, organization_id, bank_account_id, statement_id, period_start, period_end,
  status, statement_opening, statement_closing, auto_confirm_level, prepared_by)
values ('99990000-0000-0000-0000-00000000a2aa', 221, '99990000-0000-0000-0000-000000000101', '99990000-0000-0000-0000-000000000102',
  '2026-01-01', '2026-01-31', 'DRAFT', 0, 100, 'HIGH_ONLY', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

-- ⚠️ NOT SEEDED HERE, DELIBERATELY: the matching GL-side posting that would let
-- fn_mfin_bank_recon_auto_match's rule R2 confirm a real pair against the bank line above.
-- `mfin.v_bank_gl_line` is a VIEW (not a base table), joining posted journal lines to their
-- bank account through the organization's accounting book, so producing a row in it means
-- posting a real journal -- through `mfin.fn_mfin_write_journal` (whose exact argument list
-- has changed across this repo's history; check `supabase/migrations/20261013190000_mfin_ledger_function_audit_hardening.sql`
-- for the live signature) against an OPEN accounting period for org 221's legal entity
-- (see `mfin_c8z_02_opening_balance_zappos221_PROPOSED.sql` for the shape of that
-- precondition). This file was never run against a live database, so rather than guess at
-- that posting and risk silently seeding something structurally wrong, `03_concurrent_auto_match_no_double_confirm.mjs`
-- posts it itself, at the top of the script, in the same connection that runs the rest of
-- that scenario -- see that file's own comments for exactly what it does and why it is
-- written there instead of here.

-- One pre-start item on org 221, for the RLS cross-org read/write script.
insert into mfin.bank_reconciliation_prestart_item (id, organization_id, reconciliation_id, bank_account_id,
  item_date, amount, note, status, created_by)
values ('99990000-0000-0000-0000-00000000aaaa', 221, '99990000-0000-0000-0000-000000000099', '99990000-0000-0000-0000-000000000001',
  '2025-12-31', 50, 'RLS test fixture pre-start item', 'ACTIVE', '11111111-1111-1111-1111-111111111221')
on conflict (id) do nothing;

commit;

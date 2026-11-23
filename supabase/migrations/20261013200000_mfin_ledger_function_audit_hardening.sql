-- Druthion One -- Sprint 2 / A8 LEDGER FUNCTION AUDIT: defense-in-depth hardening for mfin.fn_mfin_resolve_book.
--
-- THE FINDING
--   Auditing every SECURITY DEFINER function in schema `mfin` that reads or writes journal_entry, journal_entry_line,
--   posting_batch, account_period_balance or any other mfin table with its own organization_id (the A8 audit this
--   migration's number follows) found no function reachable by `authenticated` that fails to derive its organization
--   from admin.fn_caller_organization_id() (directly, or through mfin.fn_mfin_read_org / mfin.fn_mfin_write_org), or
--   that accepts a caller-supplied record id without revalidating it against that organization before use. Full
--   findings table: supabase/tests/mfin_ledger_function_audit_20261013190000_test.sql's own header and this repo's
--   handover notes.
--
--   One internal helper does derive nothing of its own: mfin.fn_mfin_resolve_book(p_organization_id, p_book_code)
--   trusts its FIRST argument completely and uses it to look up an accounting_book. It is reachable ONLY from other
--   mfin functions (EXECUTE is revoked from authenticated and anon — 20260930232000 PART 6), and grep across every
--   migration that calls it (20260930232000, 20260930233000, 20260930236000, 20261013190000) confirms every single
--   call site passes exactly a v_org that was JUST derived from admin.fn_caller_organization_id() via
--   mfin.fn_mfin_read_org or mfin.fn_mfin_write_org, in the same function, a few lines earlier. There is no currently
--   reachable path where p_organization_id differs from the caller's own active organization.
--
--   That makes this migration a HARDENING, not a fix for a live hole: the function sits in the hot path of every
--   report, the dashboard, the general ledger, journal/posting-batch lists, collections, expenses, manual journals and
--   opening balances, and its only protection today is (a) the REVOKE staying in place and (b) every future caller
--   remembering to derive v_org correctly before calling it. Neither is self-enforcing. Adding the same check this
--   function's callers already perform, INSIDE the function itself, costs nothing (every real call already satisfies
--   it) and turns a silent trust assumption into an enforced one, so a future caller mistake raises here instead of
--   quietly resolving another organization's book.
--
-- ⚠️ WHY NO OTHER INTERNAL HELPER GETS THIS TREATMENT
--   mfin.fn_mfin_post_pending_for_organization(p_organization_id) LOOKS identical but is NOT: besides the session RPC
--   (fn_mfin_post_pending_documents), it is also called directly, as `postgres`, with no session and no
--   admin.fn_caller_organization_id() to check against, by 20260930231000's own PART 4 BACKLOG loop (and by any
--   future equivalent repair job iterating every organization). The same is true of mfin.fn_mfin_post_document,
--   mfin.fn_mfin_batch_for and mfin.fn_mfin_period_for_date, which run inside a deferred COMMIT trigger and the same
--   backlog loop. Adding this migration's check to any of those would make a legitimate operator repair job raise
--   instead of running. fn_mfin_resolve_book has no such caller — every site is a live authenticated session — which
--   is exactly what this migration's own preflight (PART 0) confirms before changing anything.
--
-- APPLY:    after 20261013190000, as postgres
-- ROLLBACK: supabase/rollbacks/20261013200000_mfin_ledger_function_audit_hardening_rollback.sql
-- VERIFY:   supabase/tests/mfin_ledger_function_audit_20261013190000_test.sql (COVERAGE section)
-- NOT APPLIED to any database.
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0 — PREFLIGHT: confirm the function exists with the exact signature this migration replaces, and that it is
-- still (as of this writing) unreachable by authenticated/anon -- the fact this hardening depends on, not assumes.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
begin
  if to_regprocedure('mfin.fn_mfin_resolve_book(bigint,text)') is null then
    raise exception 'PREFLIGHT FAILED: mfin.fn_mfin_resolve_book(bigint,text) does not exist. 20260930232000 has not been applied, or the signature has changed. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null then
    raise exception 'PREFLIGHT FAILED: admin.fn_caller_organization_id() does not exist. Nothing was changed.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_resolve_book(bigint,text)'::regprocedure, 'EXECUTE') then
    raise exception 'PREFLIGHT FAILED: mfin.fn_mfin_resolve_book is already reachable by authenticated. That is a live finding to fix by REVOKE, not by adding an internal check on top of an open door. Nothing was changed.';
  end if;
  raise notice 'PREFLIGHT PASSED: mfin.fn_mfin_resolve_book(bigint,text) exists, admin.fn_caller_organization_id() exists, authenticated has no EXECUTE on it today.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — THE HARDENING: same signature, same behaviour for every existing caller (all of which already pass exactly
-- admin.fn_caller_organization_id()'s own value), one new guard for every caller that does not.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_resolve_book(p_organization_id bigint, p_book_code text)
returns uuid
language plpgsql
stable
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_book uuid; v_code text := nullif(btrim(coalesce(p_book_code, '')), '');
begin
  -- ⚠️ 20261013200000: every current caller (fn_mfin_run_report, fn_mfin_dashboard_summary, fn_mfin_general_ledger,
  --    fn_mfin_list_journal_entries, fn_mfin_list_posting_batches, fn_mfin_list_collections, fn_mfin_collections_summary,
  --    fn_mfin_list_expenses, fn_mfin_create_manual_journal_core, fn_mfin_post_opening_balances) is a live, authenticated
  --    session RPC that derives p_organization_id from admin.fn_caller_organization_id() a few lines before calling this
  --    function -- see this migration's own header. This check costs those callers nothing and closes the only path by
  --    which a FUTURE caller forgetting that step could resolve another organization's accounting book.
  if p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'Internal: fn_mfin_resolve_book was called with an organization that is not the caller''s active one.'
      using errcode = '42501';
  end if;

  if v_code is not null then
    select ab.id into v_book from mfin.accounting_book ab
    where ab.organization_id = p_organization_id and upper(ab.book_code) = upper(v_code)
    order by (ab.status = 'ACTIVE') desc, ab.created_at limit 1;
    if v_book is null then
      raise exception 'No accounting book with code "%" exists in this organization.', v_code using errcode = 'no_data_found';
    end if;
    return v_book;
  end if;
  select ab.id into v_book from mfin.accounting_book ab
  where ab.organization_id = p_organization_id and ab.status = 'ACTIVE'
  order by ab.created_at, ab.id limit 1;
  return v_book;
end $$;

-- ⚠️ Grants are UNCHANGED on purpose: this is CREATE OR REPLACE on the same signature, so the existing
--    revoke-from-authenticated/anon, grant-to-service_role posture from 20260930232000 PART 6 carries over untouched.
--    Re-stated here only as a postcondition, never re-applied, so this migration cannot silently WIDEN access while
--    narrowing behaviour.

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — POSTCONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
begin
  if has_function_privilege('authenticated', 'mfin.fn_mfin_resolve_book(bigint,text)'::regprocedure, 'EXECUTE')
     or (exists (select 1 from pg_roles where rolname = 'anon')
         and has_function_privilege('anon', 'mfin.fn_mfin_resolve_book(bigint,text)'::regprocedure, 'EXECUTE')) then
    raise exception 'POST Q1 FAILED: mfin.fn_mfin_resolve_book is reachable by authenticated or anon after this migration. That must never change here.';
  end if;
  if position('fn_mfin_resolve_book was called with an organization' in
      (select pg_get_functiondef('mfin.fn_mfin_resolve_book(bigint,text)'::regprocedure))) = 0 then
    raise exception 'POST Q2 FAILED: the new guard is not present in the committed function body.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $$;

commit;

notify pgrst, 'reload schema';

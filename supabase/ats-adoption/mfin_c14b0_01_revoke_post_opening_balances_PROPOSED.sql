-- Druthion One / MFin C14b-0 — close a live hole: clients may no longer call mfin.fn_mfin_post_opening_balances.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c14b0_01_revoke_post_opening_balances_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c14b0_01_revoke_post_opening_balances_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c14b0_01_revoke_post_opening_balances_TEST.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file. It changes one grant, nothing else.
-- ⚠️ Not in the owner's C14b list: added during the C14b run as the conservative fix for what C14b-3's discovery found.
--
-- ============================================================================
-- THE HOLE (found 2026-10-24 while building C14b-3)
-- ============================================================================
-- The LIVE fn_mfin_post_opening_balances is not 20260930236000's (go-live) function. 20261013190000 (fiscal lifecycle,
-- PART I, "thread is_adjustment through") rewrote it from a much older shape; production's body md5 bb015ca7… is
-- exactly that rewrite (LF). The rewrite:
--   - checks CREATE on MFIN_ADM_PERIOD (OWNER, CONTROLLER, MFIN_ADMIN, FINAD hold it), not CREATE on MFIN_ADM_IMPORT;
--   - passes the caller's `lines` straight to mfin.fn_mfin_write_journal, which takes raw journal lines
--     { a: <account uuid>, dr, cr, d, c: <customer uuid>, v: <vendor uuid>, p: <project uuid> } and checks only that
--     debits equal credits; whatever does not balance is plugged to 3900;
--   - has none of go-live's checks: no account lookup by code, no refusal of control accounts, headings, inactive
--     accounts, duplicates or 3900, no "already posted" guard, no future-date refusal.
-- So a user with CREATE on Periods can post a journal to ANY account uuid in their book: receivable / payable control
-- accounts (bypassing documents), headings, and even another organization's accounts, with any customer / vendor id.
-- Reproduced on the production-shaped PGlite stack with the live body: an OWNER posted Dr 5,000 to control account
-- 1100 and Cr 1,000 to an account of another organization's chart in one call.
-- Meanwhile the screen (OpeningBalancesPanel.tsx) sends { accountCode, debit, credit }, which the live function cannot
-- read: every such call ends in "journal does not balance (Dr 0 / Cr 0)". The panel cannot work in production today,
-- so revoking client execute breaks nothing that works.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
-- Revoke EXECUTE on the function from public, anon and authenticated. Nothing else changes: the body is untouched
-- (pinned below), service_role keeps whatever it has, and the staged opening-balance path (C14b-3) uses its own
-- internal copy behind its own validation. C14b-6 (retire the old path) requires this file to be applied.
-- The VERIFY lists any opening-balance journal that already shows the hole was used.
--
-- Schema: mfin. Transactional.

begin;

do $$
declare v_md5 text;
begin
  select md5(p.prosrc) into v_md5 from pg_proc p where p.oid = to_regprocedure('mfin.fn_mfin_post_opening_balances(jsonb)');
  if v_md5 is null then raise exception 'C14b-0 preflight: mfin.fn_mfin_post_opening_balances(jsonb) not found. Nothing was changed.'; end if;
  if v_md5 <> 'bb015ca7c03c3a115657d71e440c4b35' then
    raise exception 'C14b-0 preflight (drift): fn_mfin_post_opening_balances body md5 is %, expected bb015ca7c03c3a115657d71e440c4b35 (the 20261013190000 body). Re-read it before revoking. Nothing was changed.', v_md5;
  end if;
  if not has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then
    raise exception 'C14b-0 preflight: authenticated already cannot execute fn_mfin_post_opening_balances (already applied?). Nothing was changed.';
  end if;
end $$;

revoke execute on function mfin.fn_mfin_post_opening_balances(jsonb) from public, anon, authenticated;

do $$
begin
  if has_function_privilege('authenticated', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute')
     or has_function_privilege('anon', 'mfin.fn_mfin_post_opening_balances(jsonb)', 'execute') then
    raise exception 'fn_mfin_post_opening_balances is still executable by a client role.';
  end if;
  if (select md5(prosrc) from pg_proc where oid = 'mfin.fn_mfin_post_opening_balances(jsonb)'::regprocedure) <> 'bb015ca7c03c3a115657d71e440c4b35' then
    raise exception 'fn_mfin_post_opening_balances body changed.';
  end if;
  raise notice 'C14b-0 applied: clients can no longer call fn_mfin_post_opening_balances; its body is unchanged.';
end $$;

notify pgrst, 'reload schema';

commit;

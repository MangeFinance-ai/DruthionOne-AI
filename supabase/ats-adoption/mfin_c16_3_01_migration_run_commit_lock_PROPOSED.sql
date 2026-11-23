-- Druthion One / MFin C16-3 — an opening import and a migration sign-off can no longer interleave.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_c16_3_01_migration_run_commit_lock_PROPOSED_rollback.sql
-- Read-only verify: supabase/ats-adoption/mfin_c16_3_01_migration_run_commit_lock_VERIFY.sql
-- Rolled-back test: supabase/ats-adoption/mfin_c16_3_01_migration_run_commit_lock_TEST.sql (one session: the lock is taken)
-- Two-session proof: supabase/ats-adoption/race/mfin_c16_race_signoff_vs_commit.sh (BRANCH database only)
-- md5 query (read-only, before applying): supabase/ats-adoption/mfin_c16_md5_QUERY.sql
--
-- ⚠️ SQL EDITOR: no table is created. If it offers "Run and enable RLS", choose "Run without RLS".
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
-- ⚠️ Rebuilds ONE function, pinned: mfin.fn_mfin_guard_migration_lock() 41cfc02e2fe07ece7fc9042b192b430f (C14b-5, LF)
--    → 19885dc8f99658fa51524c6a638682bb (asserted in the postcheck). Its three triggers are not touched.
--
-- ============================================================================
-- THE RACE (C16_DRIFT C2)
-- ============================================================================
-- The import commit takes the per-organization IMPORT advisory lock; sign-off (fn_mfin_migration_complete) and reopen take
-- the MIGRATION-RUN advisory lock and the run row FOR UPDATE. They share no lock, and the commit reads the run without one:
--   A. commit in flight, then sign-off: the Compare cannot see the uncommitted opening invoice, so the run is signed off
--      without it; the commit then lands in a COMPLETED run.
--   B. sign-off in flight, then commit: the migration lock trigger reads the run as still IN_PROGRESS (the sign-off is not
--      committed), so the opening import goes through; the sign-off then commits a Compare without it.
--
-- ============================================================================
-- THE FIX
-- ============================================================================
-- fn_mfin_guard_migration_lock — the trigger every opening write already meets (opening invoices and bills in import
-- context, OPENING_BALANCE journals, reversing the opening journal) — first takes the SAME lock as sign-off and reopen:
--   pg_advisory_xact_lock(hashtextextended('mfin.migration_run:' || organization_id, 0))
-- and only then reads whether the book's migration is complete. Held to the end of the transaction, so:
--   A. the sign-off waits for the commit; its Compare (a later statement) then includes the import;
--   B. the commit waits for the sign-off; its check (a later statement, READ COMMITTED) then sees COMPLETED and refuses.
-- WHY THE TRIGGER, NOT fn_mfin_import_commit: every path that writes an opening item is covered — the Import Center
-- commit (open-ar, open-ap, opening-tb), the old fn_mfin_import_run (live until C14b-6), opening-balance posting and
-- the opening reversal — and the 500-line commit body is not rewritten.
-- WHO WAITS: only opening writes. An ordinary invoice, bill or journal is not in import context and not OPENING_BALANCE,
-- so it takes no lock. Opening writes of one organization already queue on the import lock; sign-off is rare.
-- DEADLOCK: lock order is always import lock → migration-run lock (commit, old import). No function takes the
-- migration-run lock and then the import lock (sign-off, reopen and start take only the migration-run lock).
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_md5 text;
begin
  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure('mfin.fn_mfin_guard_migration_lock()');
  if v_md5 = '19885dc8f99658fa51524c6a638682bb' then
    raise exception 'C16-3 preflight: already applied. Nothing was changed.';
  end if;
  if v_md5 is distinct from '41cfc02e2fe07ece7fc9042b192b430f' then
    raise exception 'C16-3 preflight (drift): mfin.fn_mfin_guard_migration_lock() md5 is %, expected 41cfc02e2fe07ece7fc9042b192b430f (C14b-5). Nothing was changed.', coalesce(v_md5, 'missing');
  end if;
  if (select count(*) from pg_trigger where not tgisinternal and tgfoid = 'mfin.fn_mfin_guard_migration_lock()'::regprocedure
      and tgname in ('trg_mfin_0_migration_lock_journal', 'trg_mfin_0_migration_lock_ar_invoice', 'trg_mfin_0_migration_lock_ap_invoice')) <> 3 then
    raise exception 'C16-3 preflight (drift): the three C14b-5 migration-lock triggers are not all present. Nothing was changed.';
  end if;
  -- Sign-off and reopen must take the lock this file shares with them.
  if (select count(*) from pg_proc where oid in (to_regprocedure('mfin.fn_mfin_migration_complete(jsonb)'), to_regprocedure('mfin.fn_mfin_migration_reopen(jsonb)'))
      and position('hashtextextended(''mfin.migration_run:'' || v_org, 0)' in prosrc) > 0) <> 2 then
    raise exception 'C16-3 preflight (drift): fn_mfin_migration_complete / _reopen no longer take the migration-run lock this file shares. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The trigger function, with the lock.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_migration_lock()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'pg_temp'
as $function$
declare v_book uuid; v_what text;
begin
  if tg_table_name = 'journal_entry' then
    if tg_op = 'INSERT' and new.source_document_type = 'OPENING_BALANCE' then
      v_book := new.accounting_book_id; v_what := 'post opening balances';
    elsif tg_op = 'UPDATE' and old.source_document_type = 'OPENING_BALANCE'
          and new.reversal_journal_entry_id is distinct from old.reversal_journal_entry_id then
      v_book := old.accounting_book_id; v_what := 'reverse the opening journal';
    end if;
  elsif mfin.fn_mfin_import_context() then
    v_book := new.accounting_book_id;
    v_what := case tg_table_name when 'ar_invoice' then 'import opening invoices' else 'import opening bills' end;
  end if;
  if v_book is null then return new; end if;
  -- C16-3: the lock sign-off and reopen take, held to the end of the transaction, BEFORE reading the run's status. A
  -- sign-off in flight is waited for, and the check below (a new statement, so a new snapshot) then sees it COMPLETED;
  -- a sign-off that starts after this waits for this transaction, so its Compare includes what this writes.
  perform pg_advisory_xact_lock(hashtextextended('mfin.migration_run:' || new.organization_id, 0));
  if mfin.fn_mfin_migration_book_locked(v_book) then
    raise exception 'The migration of this book is complete, so nobody can % for it. Reopen the migration run (APPROVE on Import, with a reason) first.', v_what
      using errcode = '23514';
  end if;
  return new;
end;
$function$;
revoke all on function mfin.fn_mfin_guard_migration_lock() from public, anon, authenticated;

-- ============================================================================
-- PART 3 — Postcheck.
-- ============================================================================
do $$
declare v_md5 text;
begin
  select md5(prosrc) into v_md5 from pg_proc where oid = 'mfin.fn_mfin_guard_migration_lock()'::regprocedure;
  if v_md5 <> '19885dc8f99658fa51524c6a638682bb' then
    raise exception 'C16-3 postcheck: fn_mfin_guard_migration_lock md5 is %, expected 19885dc8f99658fa51524c6a638682bb.', v_md5;
  end if;
  if (select count(*) from pg_trigger where not tgisinternal and tgfoid = 'mfin.fn_mfin_guard_migration_lock()'::regprocedure) <> 3 then
    raise exception 'C16-3 postcheck: expected the three migration-lock triggers.';
  end if;
  if has_function_privilege('authenticated', 'mfin.fn_mfin_guard_migration_lock()', 'execute') then
    raise exception 'C16-3 postcheck: the trigger function must not be executable by authenticated.';
  end if;
  raise notice 'C16-3 applied: opening writes now take the migration-run lock before checking the run.';
end $$;

notify pgrst, 'reload schema';

commit;

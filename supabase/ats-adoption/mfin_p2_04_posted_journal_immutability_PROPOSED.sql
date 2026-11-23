-- Druthion One / MFin Build Playbook P2 — posted-journal immutability triggers.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p2_04_posted_journal_immutability_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Playbook gap G2: "No immutability triggers on posted journal lines
-- (protection is by grants only)." Confirmed read-only against production
-- 2026-10-22:
--   - mfin.journal_entry and mfin.journal_entry_line have NO triggers at all.
--   - `authenticated` holds only SELECT on both tables; every UPDATE/DELETE
--     grant belongs to `postgres`/`service_role`.
--   - Every SECURITY DEFINER function in mfin runs as the table owner, so it
--     bypasses those grants entirely — the grants protect against a stray
--     direct client call, not against a bug in a future SECURITY DEFINER
--     function (including one written in a later playbook phase) that
--     updates or deletes a POSTED row.
--   - The one legitimate exception, read directly from `fn_mfin_reverse_journal`:
--     it UPDATEs the ORIGINAL posted journal_entry to set
--     `reversal_journal_entry_id`, `updated_at`, `updated_by` — nothing else.
--     It never touches journal_entry_line, and never deletes anything.
--
-- This migration makes that one exception the ONLY thing a trigger allows,
-- and blocks every other UPDATE/DELETE against a POSTED entry or any of its
-- lines, regardless of which function or role attempts it.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if either trigger already exists, or if
--           fn_mfin_reverse_journal no longer matches the single-exception
--           shape this file was written against (so a future rewrite of that
--           function can't silently start relying on a wider hole than this
--           trigger allows).
--   PART 2  mfin.fn_mfin_guard_journal_entry_immutable() — BEFORE UPDATE/DELETE
--           on journal_entry. DELETE of a POSTED row: always blocked. UPDATE
--           of a POSTED row: blocked unless the only columns changing are
--           reversal_journal_entry_id, updated_at, updated_by, and
--           reversal_journal_entry_id is going from NULL to NOT NULL (the
--           reversal-linking case) — every other column must be unchanged.
--   PART 3  mfin.fn_mfin_guard_journal_entry_line_immutable() — BEFORE
--           UPDATE/DELETE on journal_entry_line. Blocked outright whenever the
--           parent journal_entry is POSTED. No function updates or deletes a
--           line after posting today, so there is no exception to carve out.
--   PART 4  Attach both triggers.
--   PART 5  Closing assertions: the reversal path still works in principle
--           (asserted by shape, not by executing a reversal — this file does
--           not create test data).
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_def text;
begin
  if exists (
    select 1 from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'mfin' and c.relname = 'journal_entry' and t.tgname = 'trg_mfin_guard_journal_entry_immutable'
  ) then
    raise exception 'trg_mfin_guard_journal_entry_immutable already exists. Nothing was changed.';
  end if;
  if exists (
    select 1 from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'mfin' and c.relname = 'journal_entry_line' and t.tgname = 'trg_mfin_guard_journal_entry_line_immutable'
  ) then
    raise exception 'trg_mfin_guard_journal_entry_line_immutable already exists. Nothing was changed.';
  end if;

  select pg_get_functiondef(p.oid) into v_def
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname = 'fn_mfin_reverse_journal';
  if v_def is null then
    raise exception 'fn_mfin_reverse_journal not found. This file assumes it exists and sets only reversal_journal_entry_id/updated_at/updated_by on the original entry — re-verify before applying.';
  end if;
  if v_def not ilike '%reversal_journal_entry_id = v_new%' then
    raise exception 'fn_mfin_reverse_journal no longer matches the shape this trigger was written against (expected an UPDATE setting reversal_journal_entry_id). Re-verify before applying this file — it may now need a wider or narrower exception.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — journal_entry guard.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_journal_entry_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
begin
  if tg_op = 'DELETE' then
    if old.status_code = 'POSTED' then
      raise exception 'Journal % is posted and cannot be deleted. Reverse it instead.', old.journal_number
        using errcode = 'integrity_constraint_violation';
    end if;
    return old;
  end if;

  -- tg_op = 'UPDATE'
  if old.status_code = 'POSTED' then
    if new.reversal_journal_entry_id is distinct from old.reversal_journal_entry_id
       and old.reversal_journal_entry_id is null
       and new.reversal_journal_entry_id is not null
       and new.organization_id is not distinct from old.organization_id
       and new.accounting_book_id is not distinct from old.accounting_book_id
       and new.accounting_period_id is not distinct from old.accounting_period_id
       and new.posting_batch_id is not distinct from old.posting_batch_id
       and new.journal_number is not distinct from old.journal_number
       and new.journal_date is not distinct from old.journal_date
       and new.source_module_code is not distinct from old.source_module_code
       and new.source_document_type is not distinct from old.source_document_type
       and new.source_document_id is not distinct from old.source_document_id
       and new.description is not distinct from old.description
       and new.transaction_currency_code is not distinct from old.transaction_currency_code
       and new.functional_currency_code is not distinct from old.functional_currency_code
       and new.exchange_rate is not distinct from old.exchange_rate
       and new.status_code is not distinct from old.status_code
       and new.posted_at is not distinct from old.posted_at
       and new.status is not distinct from old.status
       and new.is_adjustment is not distinct from old.is_adjustment
       and new.created_by is not distinct from old.created_by
    then
      return new; -- the one allowed case: linking a reversal to the original.
    end if;
    raise exception 'Journal % is posted. Only linking a reversal is allowed; nothing else about a posted journal may change.', old.journal_number
      using errcode = 'integrity_constraint_violation';
  end if;

  return new;
end;
$function$;

comment on function mfin.fn_mfin_guard_journal_entry_immutable is
  'Fixes G2. Blocks every UPDATE/DELETE on a POSTED journal_entry except fn_mfin_reverse_journal linking a reversal.';

-- ============================================================================
-- PART 3 — journal_entry_line guard.
-- ============================================================================
create or replace function mfin.fn_mfin_guard_journal_entry_line_immutable()
returns trigger
language plpgsql
security definer
set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare v_je_id uuid; v_status text; v_number text;
begin
  v_je_id := coalesce(new.journal_entry_id, old.journal_entry_id);
  select status_code, journal_number into v_status, v_number from mfin.journal_entry where id = v_je_id;

  if v_status = 'POSTED' then
    if tg_op = 'DELETE' then
      raise exception 'Journal % is posted. Its lines cannot be deleted.', v_number
        using errcode = 'integrity_constraint_violation';
    else
      raise exception 'Journal % is posted. Its lines cannot be changed.', v_number
        using errcode = 'integrity_constraint_violation';
    end if;
  end if;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$function$;

comment on function mfin.fn_mfin_guard_journal_entry_line_immutable is
  'Fixes G2. Blocks every UPDATE/DELETE on a journal_entry_line once its parent journal_entry is POSTED. No exception — no function updates or deletes a line after posting.';

-- ============================================================================
-- PART 4 — Attach triggers.
-- ============================================================================
create trigger trg_mfin_guard_journal_entry_immutable
  before update or delete on mfin.journal_entry
  for each row execute function mfin.fn_mfin_guard_journal_entry_immutable();

create trigger trg_mfin_guard_journal_entry_line_immutable
  before update or delete on mfin.journal_entry_line
  for each row execute function mfin.fn_mfin_guard_journal_entry_line_immutable();

-- ============================================================================
-- PART 5 — Closing assertions.
-- ============================================================================
do $$
begin
  if not exists (
    select 1 from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'mfin' and c.relname = 'journal_entry' and t.tgname = 'trg_mfin_guard_journal_entry_immutable'
  ) then
    raise exception 'trg_mfin_guard_journal_entry_immutable was not created.';
  end if;
  if not exists (
    select 1 from pg_trigger t join pg_class c on c.oid = t.tgrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'mfin' and c.relname = 'journal_entry_line' and t.tgname = 'trg_mfin_guard_journal_entry_line_immutable'
  ) then
    raise exception 'trg_mfin_guard_journal_entry_line_immutable was not created.';
  end if;
  raise notice 'Both immutability triggers created. IMPORTANT for the owner to verify once applied: run an actual void/reversal through the app against a POSTED journal in a non-production copy and confirm it still succeeds — this file could not execute that test itself.';
end $$;

notify pgrst, 'reload schema';

commit;

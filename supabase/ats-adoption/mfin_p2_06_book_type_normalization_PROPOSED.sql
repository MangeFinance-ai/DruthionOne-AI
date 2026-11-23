-- Druthion One / MFin Build Playbook P2 — normalize accounting_book.book_type.
-- Forward-only. Rollback: supabase/ats-adoption/rollbacks/mfin_p2_06_book_type_normalization_PROPOSED_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Playbook gap G6: book_type is free text (confirmed read-only: PRIMARY x4,
-- "DTS LLC" x1, "LEDGER" x1). Owner confirmed 2026-10-22: org 178 genuinely
-- has two legal entities — DTS LLC and DTS PVT LTD — each with its own book.
-- Re-verified read-only: both books already have the CORRECT distinction in
-- book_code (PRIMARY / SECONDARY) and in legal_entity_id (two different
-- entities). book_type just duplicates that with inconsistent text:
--
--   book_id a49f55ff...   book_code PRIMARY   book_type 'DTS LLC'  legal_entity DTS LLC
--   book_id 00ba918a...   book_code SECONDARY book_type 'LEDGER'  legal_entity DTS PVT LTD
--
-- No function anywhere in mfin reads book_type to make a decision (confirmed
-- read-only: only fn_mfin_provision_organization_defaults references the
-- column at all, and not as a filter condition) — so this is a pure data-
-- quality and future-safety fix, not a behavior change for any existing path.
--
-- ⚠️ NOT APPLIED TO PRODUCTION BY THIS SESSION. This is a PROPOSED file.
--
-- ✅ CONFIRMED APPLIED to production (owner's read, 2026-10-31):
--    chk_mfin_accounting_book_type exists live and enforces
--    book_type in ('PRIMARY', 'SECONDARY') on mfin.accounting_book. Not
--    independently re-verified by this session (no production access). See
--    supabase/ats-adoption/live-snapshots/C16_DRIFT.md and
--    docs/mfin-playbook/reports/evidence/2026-10-31/mfin_p2_06_confirmed_applied_2026-10-31.md.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses unless the live data matches EXACTLY what was
--           confirmed above: 4 rows with book_type = book_code = 'PRIMARY',
--           one row with book_code 'PRIMARY'/book_type 'DTS LLC' at the exact
--           id a49f55ff-a33c-4f5b-93a7-0eb748e10f1f, one row with book_code
--           'SECONDARY'/book_type 'LEDGER' at the exact id
--           00ba918a-6133-4162-9715-f33b2a5f9ddf. If the data has moved on
--           since 2026-10-22, this refuses rather than normalizing blind.
--   PART 2  Corrects the two org-178 rows: book_type := book_code.
--   PART 3  Adds `check (book_type in ('PRIMARY', 'SECONDARY'))`. Only these
--           two values exist in any organization today; a real third value
--           (e.g. CONSOLIDATION, STATUTORY) gets its own migration that adds
--           it to this list when an organization actually needs one.
--   PART 4  Adds a partial unique index: at most one ACTIVE PRIMARY book per
--           legal_entity_id (not per organization — org 178 shows a single
--           organization can legitimately have more than one legal entity,
--           each with its own PRIMARY book).
--   PART 5  Closing assertions.
--
-- Schema: mfin. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare v_primary_matching int; v_dts_row record; v_ledger_row record;
begin
  select count(*) into v_primary_matching from mfin.accounting_book
  where book_code = 'PRIMARY' and book_type = 'PRIMARY';
  if v_primary_matching <> 4 then
    raise exception 'Expected exactly 4 books already matching book_code=book_type=PRIMARY, found %. Data has moved — re-verify before applying.', v_primary_matching;
  end if;

  select book_code, book_type, legal_entity_id into v_dts_row
  from mfin.accounting_book where id = 'a49f55ff-a33c-4f5b-93a7-0eb748e10f1f'::uuid;
  if v_dts_row.book_code is null or v_dts_row.book_code <> 'PRIMARY' or v_dts_row.book_type <> 'DTS LLC' then
    raise exception 'Book a49f55ff... no longer matches (book_code PRIMARY, book_type ''DTS LLC''). Re-verify before applying.';
  end if;

  select book_code, book_type, legal_entity_id into v_ledger_row
  from mfin.accounting_book where id = '00ba918a-6133-4162-9715-f33b2a5f9ddf'::uuid;
  if v_ledger_row.book_code is null or v_ledger_row.book_code <> 'SECONDARY' or v_ledger_row.book_type <> 'LEDGER' then
    raise exception 'Book 00ba918a... no longer matches (book_code SECONDARY, book_type ''LEDGER''). Re-verify before applying.';
  end if;

  if v_dts_row.legal_entity_id = v_ledger_row.legal_entity_id then
    raise exception 'Expected these two books to belong to two DIFFERENT legal entities; they share one (%). Re-verify before applying — the unique-per-entity index in PART 4 would then wrongly allow only one PRIMARY for both.', v_dts_row.legal_entity_id;
  end if;
end $$;

-- ============================================================================
-- PART 2 — Correct the two org-178 rows.
-- ============================================================================
update mfin.accounting_book
set book_type = book_code, updated_at = now()
where id in ('a49f55ff-a33c-4f5b-93a7-0eb748e10f1f'::uuid, '00ba918a-6133-4162-9715-f33b2a5f9ddf'::uuid);

-- ============================================================================
-- PART 3 — Lock the vocabulary down.
-- ============================================================================
alter table mfin.accounting_book
  add constraint chk_mfin_accounting_book_type check (book_type in ('PRIMARY', 'SECONDARY'));

-- ============================================================================
-- PART 4 — One active PRIMARY book per legal entity.
-- ============================================================================
create unique index uq_mfin_accounting_book_one_primary_per_entity
  on mfin.accounting_book (legal_entity_id)
  where book_type = 'PRIMARY' and status = 'ACTIVE';

-- ============================================================================
-- PART 5 — Closing assertions.
-- ============================================================================
do $$
declare v_mismatched int;
begin
  select count(*) into v_mismatched from mfin.accounting_book where book_type <> book_code;
  if v_mismatched <> 0 then
    raise exception 'Expected book_type to equal book_code for every row after this fix, found % mismatch(es).', v_mismatched;
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

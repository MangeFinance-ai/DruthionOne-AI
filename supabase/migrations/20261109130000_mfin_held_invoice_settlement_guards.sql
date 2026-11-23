-- Druthion One / MFin v2 Sprint 7.5, migration D — the first payment posts a held invoice; a credit note against one is refused.
-- Forward-only. Rollback: supabase/rollbacks/20261109130000_mfin_held_invoice_settlement_guards_rollback.sql
--
-- ⚠️ NOT APPLIED ANYWHERE. Written in the repository only. Needs A and C. APPLY ORDER IS A, C, D, B, then E (B is the switch).
--
-- OWNER RULE (final): an invoice created in the builder stays editable until its FIRST PAYMENT is recorded. Recording the payment
-- posts it to the ledger and locks it. After that the only corrections are a credit note or a void. No time-based rule.
--
-- (1) RECEIPT ALLOCATION POSTS A HELD INVOICE FIRST. A NEW BEFORE INSERT trigger on mfin.receipt_allocation. When the allocation
--     names an invoice that is HELD (posting_hold, status DRAFT, no journal entry) it calls mfin.fn_mfin_post_held_invoice (migration
--     C: the SAME routine fn_mfin_post_ar_invoice uses: clears the hold, posts through the posting engine) and then lets the
--     allocation proceed, all inside the allocation's own transaction. If posting fails (closed period, no control account, no
--     2120 tax account) the statement fails with the server's own sentence and NOTHING is kept: not the allocation, not the
--     journal entry, not the cleared hold. Every route into mfin.receipt_allocation is covered by this one trigger
--     (fn_mfin_allocate_receipt, fn_mfin_allocate_receipt_many, the go-live and import paths); none of them can hold an invoice.
--     TRIGGER ORDER (owner instruction): BEFORE triggers fire in name order, and this one is named trg_mfin_0_post_held_before_allocation
--     (the repository's trg_mfin_0_ prefix, as the migration-lock triggers of 20261025171300) so it sorts BEFORE
--     trg_mfin_guard_receipt_allocation. The invoice is therefore already POSTED when the settlement guard looks at it. The guard's own
--     refusals (an over-allocation, a voided invoice) still come, and when one does the WHOLE statement is undone, the posting included,
--     so nothing is kept for a refused allocation. (A voided invoice is never held, so it is never posted here.) The dry-run asserts the
--     order from pg_trigger (check 4c).
--     If anything later in the statement fails, the whole statement (the posting included) is undone.
--
-- (2) A CREDIT NOTE AGAINST A HELD INVOICE IS REFUSED. A NEW BEFORE INSERT trigger on mfin.ar_credit_note:
--     'This invoice is not in the ledger yet. Edit it or void it instead.' A credit note reverses part of a receivable that was
--     never booked; the owner's rule is to edit the invoice (it is still editable) or void it.
--
-- THE PATHS FOUND (docs/mfin-v2/SPRINT75-MAP.md, recon addendum):
--   · receipt allocation  - every route inserts into mfin.receipt_allocation: ONE trigger covers them all (1).
--   · credit note         - fn_mfin_create_ar_credit_note inserts mfin.ar_credit_note naming the invoice: guarded (2).
--   · bank reconciliation - matches statement lines to journal entries / receipts, never to an invoice: nothing to guard.
--   · customer statement / ageing - READ the invoice's outstanding amount; they reduce nothing. See GAPS G42.
--   · imports             - never hold (they insert rows with the default hold = false and post explicitly).
--
-- A VOIDED held invoice keeps posting_hold = true but is VOID, so neither trigger treats it as held: an allocation reaches the
-- existing guard, which says "That invoice has been voided and cannot be paid."
--
-- WHY posting_hold AND NOT "status DRAFT" ALONE. Every held invoice is a DRAFT, but a DRAFT is also what every ordinary invoice is
-- between its insert and its commit-time posting. Testing DRAFT alone could change a caller that creates and allocates in one
-- transaction; the hold flag cannot. Callers that never hold behave exactly as today.

begin;

do $pre$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    raise exception 'Migration A (mfin.ar_invoice.posting_hold) must be applied first.';
  end if;
  if to_regprocedure('mfin.fn_mfin_post_held_invoice(uuid)') is null then
    raise exception 'Migration C (mfin.fn_mfin_post_held_invoice) must be applied first.';
  end if;
end $pre$;

create or replace function mfin.fn_mfin_post_held_before_allocation()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if new.status = 'ACTIVE'
     and exists (select 1 from mfin.ar_invoice i
                 where i.id = new.ar_invoice_id and i.posting_hold and i.status_code = 'DRAFT' and i.posted_journal_entry_id is null) then
    perform mfin.fn_mfin_post_held_invoice(new.ar_invoice_id);
  end if;
  return new;
end $$;

create or replace function mfin.fn_mfin_refuse_held_credit_note()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  if new.status = 'ACTIVE'
     and exists (select 1 from mfin.ar_invoice i
                 where i.id = new.ar_invoice_id and i.posting_hold and i.status_code = 'DRAFT' and i.posted_journal_entry_id is null) then
    raise exception 'This invoice is not in the ledger yet. Edit it or void it instead.'
      using errcode = 'object_not_in_prerequisite_state';
  end if;
  return new;
end $$;

revoke all on function mfin.fn_mfin_post_held_before_allocation() from public, anon, authenticated;
revoke all on function mfin.fn_mfin_refuse_held_credit_note() from public, anon, authenticated;

drop trigger if exists trg_mfin_guard_held_receipt_allocation on mfin.receipt_allocation;
drop trigger if exists trg_mfin_post_held_before_allocation on mfin.receipt_allocation;
drop trigger if exists trg_mfin_0_post_held_before_allocation on mfin.receipt_allocation;
create trigger trg_mfin_0_post_held_before_allocation
  before insert or update of status, ar_invoice_id on mfin.receipt_allocation
  for each row execute function mfin.fn_mfin_post_held_before_allocation();

drop trigger if exists trg_mfin_guard_held_credit_note on mfin.ar_credit_note;
drop trigger if exists trg_mfin_refuse_held_credit_note on mfin.ar_credit_note;
create trigger trg_mfin_refuse_held_credit_note
  before insert on mfin.ar_credit_note
  for each row execute function mfin.fn_mfin_refuse_held_credit_note();

notify pgrst, 'reload schema';

commit;

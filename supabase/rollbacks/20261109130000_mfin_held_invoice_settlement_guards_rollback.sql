-- Rollback for 20261109130000_mfin_held_invoice_settlement_guards.sql. Rollback order is E, B, D, C, A.
-- Drops the two triggers and their functions. It REFUSES while any draft invoice is held: without the allocation trigger a
-- payment could be applied to an invoice that is not in the ledger.
begin;

do $guard$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    if exists (select 1 from mfin.ar_invoice where posting_hold and status_code = 'DRAFT') then
      raise exception 'Cannot roll back: invoices are still held. Record their first payment (which posts them) or void them first.';
    end if;
  end if;
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_held(jsonb,jsonb)') is not null then
    raise exception 'Cannot roll back: migration B (the held create function) is still applied. Roll back B first.';
  end if;
end $guard$;

drop trigger if exists trg_mfin_0_post_held_before_allocation on mfin.receipt_allocation;
drop trigger if exists trg_mfin_post_held_before_allocation on mfin.receipt_allocation; -- the name an earlier draft used; nothing was ever applied under it
drop trigger if exists trg_mfin_refuse_held_credit_note on mfin.ar_credit_note;
drop function if exists mfin.fn_mfin_post_held_before_allocation();
drop function if exists mfin.fn_mfin_refuse_held_credit_note();

notify pgrst, 'reload schema';
commit;

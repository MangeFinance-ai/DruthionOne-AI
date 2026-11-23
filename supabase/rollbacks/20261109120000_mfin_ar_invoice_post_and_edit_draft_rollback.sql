-- Rollback for 20261109120000_mfin_ar_invoice_post_and_edit_draft.sql. Roll back E, B and D first (the apply order was A, C, D, B, E).
-- Drops the four functions (the three above and the period lookup fn_mfin_open_period_for). It REFUSES while any draft invoice is held, or while D's trigger (which calls the posting routine) or
-- B's held create still exists: with these functions gone, a held invoice could be neither posted nor edited.
begin;

do $guard$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    if exists (select 1 from mfin.ar_invoice where posting_hold and status_code = 'DRAFT') then
      raise exception 'Cannot roll back: invoices are still held. Record their first payment (which posts them) or void them first.';
    end if;
  end if;
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_held(jsonb,jsonb)') is not null
     or to_regprocedure('mfin.fn_mfin_post_held_before_allocation()') is not null then
    raise exception 'Cannot roll back: migration B (held create) or D (allocation trigger) is still applied. Roll back B, then D, first.';
  end if;
end $guard$;

drop function if exists mfin.fn_mfin_post_ar_invoice(jsonb);
drop function if exists mfin.fn_mfin_update_ar_invoice_draft(jsonb);
drop function if exists mfin.fn_mfin_post_held_invoice(uuid);
drop function if exists mfin.fn_mfin_open_period_for(uuid, date);

notify pgrst, 'reload schema';
commit;

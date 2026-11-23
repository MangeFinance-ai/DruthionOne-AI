-- Rollback for 20261109101000_mfin_ar_invoice_posting_hold.sql. Roll back B, D, C first (the apply order was A, C, D, B), then this one.
-- It REFUSES while any invoice is held (dropping the column would silently turn a held draft into a posted-at-next-commit one)
-- and while migration B's trigger function still reads the column.
begin;

do $guard$
declare v_held bigint;
begin
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    execute 'select count(*) from mfin.ar_invoice where posting_hold and status_code = ''DRAFT''' into v_held;
    if v_held > 0 then
      raise exception 'Cannot drop posting_hold: % invoice(s) are held. Record their first payment (which posts them) or void them first.', v_held;
    end if;
  end if;
  if exists (select 1 from pg_proc p where p.oid = to_regprocedure('mfin.fn_mfin_post_on_commit()') and p.prosrc like '%posting_hold%') then
    raise exception 'Cannot drop posting_hold: mfin.fn_mfin_post_on_commit() still reads it. Run the rollbacks of B, D and C first.';
  end if;
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_held(jsonb,jsonb)') is not null
     or to_regprocedure('mfin.fn_mfin_post_ar_invoice(jsonb)') is not null
     or to_regprocedure('mfin.fn_mfin_update_ar_invoice_draft(jsonb)') is not null
     or to_regprocedure('mfin.fn_mfin_post_held_invoice(uuid)') is not null
     or to_regprocedure('mfin.fn_mfin_post_held_before_allocation()') is not null then
    raise exception 'Cannot drop posting_hold: the held-invoice functions still exist. Run the rollbacks of B, D and C first.';
  end if;
end $guard$;

alter table mfin.ar_invoice drop column if exists posting_hold;

notify pgrst, 'reload schema';
commit;

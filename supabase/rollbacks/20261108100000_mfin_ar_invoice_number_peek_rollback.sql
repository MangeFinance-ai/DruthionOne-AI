-- Rollback for 20261108100000_mfin_ar_invoice_number_peek.sql. Removes the read-only peek; nothing else changed.
begin;
drop function if exists mfin.fn_mfin_peek_ar_invoice_number(uuid, uuid);
notify pgrst, 'reload schema';
commit;

-- Rollback for 20261109160000_mfin_ap_invoice_update_unpaid.sql. Drops the one function. Bills already edited keep their journals
-- (original renamed '-v<k>', its reversal, and the corrected journal): nothing about them is undone, and none of it needs the function.
begin;
drop function if exists mfin.fn_mfin_update_ap_invoice_unpaid(jsonb);
notify pgrst, 'reload schema';
commit;

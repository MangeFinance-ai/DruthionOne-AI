-- Rollback for mfin_b1_01_recon_matches_read_PROPOSED.sql
-- Drops the one read-only function the forward file added. No data is touched:
-- the function only reads. The Bank Reconciliation screen falls back to
-- showing unmatched lines only (its matched pane reports the read as missing).
begin;
drop function if exists mfin.fn_mfin_bank_recon_matches(uuid);
notify pgrst, 'reload schema';
commit;

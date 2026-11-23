-- Rollback for mfin_p6_01_posting_batch_review_PROPOSED.sql
begin;

drop view if exists mfin.v_posting_batch_totals;
drop function if exists mfin.fn_mfin_review_posting_batch(uuid, text, text);
drop trigger if exists trg_mfin_guard_posting_batch_review_immutable on mfin.posting_batch_review;
drop function if exists mfin.fn_mfin_guard_posting_batch_review_immutable();
drop table if exists mfin.posting_batch_review;

notify pgrst, 'reload schema';

commit;

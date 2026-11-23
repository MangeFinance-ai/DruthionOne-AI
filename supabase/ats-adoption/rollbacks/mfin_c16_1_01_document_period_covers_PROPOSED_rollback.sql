-- Rollback for mfin_c16_1_01_document_period_covers_PROPOSED.sql: drops the two period triggers and their function.
-- Changes no data and no other function.
begin;

do $$
begin
  if to_regprocedure('mfin.fn_mfin_guard_document_period()') is null then
    raise exception 'C16-1 rollback refused: C16-1 does not look applied. Nothing was changed.';
  end if;
end $$;

drop trigger if exists trg_mfin_ar_invoice_posting_period on mfin.ar_invoice;
drop trigger if exists trg_mfin_ap_invoice_posting_period on mfin.ap_invoice;
drop function mfin.fn_mfin_guard_document_period();

do $$
begin
  if exists (select 1 from pg_trigger where not tgisinternal and tgname in ('trg_mfin_ar_invoice_posting_period', 'trg_mfin_ap_invoice_posting_period'))
     or to_regprocedure('mfin.fn_mfin_guard_document_period()') is not null then
    raise exception 'C16-1 rollback incomplete.';
  end if;
end $$;

notify pgrst, 'reload schema';

commit;

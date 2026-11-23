-- Rollback for 20261109111000_mfin_ar_invoice_held_create.sql. B is applied LAST, so it is rolled back FIRST (then D, C, A).
-- Restores mfin.fn_mfin_post_on_commit() VERBATIM from 20260930231000_mfin_gl_posting.sql (LF line endings, as the repository keeps it:
-- production may have stored the original with CRLF, so the restored body can differ from the pre-B one by line endings only; compare
-- md5(replace(prosrc, chr(13), '')) = a417056f687655ae49e26d590be638ac), then drops the held create function.
-- It REFUSES while any draft invoice is held: with the old trigger body nothing would skip it and it would post at the next
-- commit-time event, and the first-payment posting (D) would no longer be the way it reaches the ledger. Record their first payment
-- (which posts them) or void them first.
begin;

do $guard$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ar_invoice' and column_name = 'posting_hold') then
    if exists (select 1 from mfin.ar_invoice where posting_hold and status_code = 'DRAFT') then
      raise exception 'Cannot roll back: invoices are still held (mfin.ar_invoice.posting_hold). Record their first payment (which posts them) or void them first.';
    end if;
  end if;
end $guard$;

create or replace function mfin.fn_mfin_post_on_commit()
returns trigger
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
begin
  -- ⚠️ NEW is the row as INSERTED. The RPC updates totals afterwards, so the
  --    engine re-reads the committed-to-be row by id instead of trusting NEW.
  perform mfin.fn_mfin_post_document(tg_argv[0], new.id);
  return null;
end $$;

drop function if exists mfin.fn_mfin_create_ar_invoice_held(jsonb, jsonb);

notify pgrst, 'reload schema';
commit;

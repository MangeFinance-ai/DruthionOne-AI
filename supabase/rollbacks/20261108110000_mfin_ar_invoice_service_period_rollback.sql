-- Rollback for 20261108110000_mfin_ar_invoice_service_period.sql.
-- Restores the idempotency wrapper from 20260930239000 verbatim, then drops the two columns.
-- ⚠️ DROPPING THE COLUMNS DELETES ANY SERVICE PERIOD ALREADY SAVED. The guard below refuses while any invoice carries one;
--    take a copy first (select id, invoice_number, service_period_start, service_period_end from mfin.ar_invoice where service_period_start is not null).
begin;

do $$
begin
  if exists (select 1 from mfin.ar_invoice where service_period_start is not null) then
    raise exception 'Rollback refused: invoices carry a service period. Copy it, then remove those values on purpose.';
  end if;
end $$;

create or replace function mfin.fn_mfin_create_ar_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_ar_invoice_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('AR_INVOICE', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_ar_invoice_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('AR_INVOICE', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;
revoke all on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) to authenticated;

alter table mfin.ar_invoice drop constraint if exists ar_invoice_service_period_chk;
alter table mfin.ar_invoice drop column if exists service_period_end, drop column if exists service_period_start;

notify pgrst, 'reload schema';
commit;

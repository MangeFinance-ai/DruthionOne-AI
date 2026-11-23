-- Rollback of 20261109110000.
-- ⚠️ Restoring the old unique indexes FAILS if two Other bills share an invoice number (different suppliers). The VERIFY lists
--    such pairs; renumber or void one first. Bills keep working; the supplier names are dropped with the column.
-- The Other vendors created on first use are left in place (ordinary vendor rows, possibly referenced by bills).
begin;
drop function if exists mfin.fn_mfin_ensure_other_vendor(jsonb);
create or replace function mfin.fn_mfin_create_ap_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
begin
  if v_key is null then return mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('AP_INVOICE', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('AP_INVOICE', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;
revoke all on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) to authenticated;
drop trigger if exists trg_mfin_ap_invoice_one_time_supplier on mfin.ap_invoice;
drop function if exists mfin.fn_mfin_ap_invoice_one_time_supplier();
drop index if exists mfin.ap_invoice_vendor_ref_norm_uq;
drop index if exists mfin.ap_invoice_entity_vendor_number_uq;
create unique index ap_invoice_vendor_ref_norm_uq on mfin.ap_invoice (legal_entity_id, vendor_id, upper(btrim(vendor_invoice_number)));
create unique index ap_invoice_entity_vendor_number_uq on mfin.ap_invoice (legal_entity_id, vendor_id, vendor_invoice_number);
alter table mfin.ap_invoice drop constraint if exists ap_invoice_one_time_supplier_name_chk;
alter table mfin.ap_invoice drop column if exists one_time_supplier_name;
notify pgrst, 'reload schema';
commit;

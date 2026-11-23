-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930239000 — MFIN master-data and document integrity
-- ═══════════════════════════════════════════════════════════════════════════════
-- Returns MFIN to the state 20260930239000 found: the create RPCs get their public
-- names back (the *_core bodies were never edited), guards / checks / unique
-- indexes / helper functions are dropped, service_item and legal_entity_currency
-- return to "RLS on, no policy, SELECT grant only", the batch allocation RPCs get
-- their 20260930233000 bodies back, Products & Services is deactivated (rows kept,
-- like every other interface rollback) and the W9_STATUS list is removed.
-- Rows written while it was applied stay (codes, names, currencies, items); only
-- the rules go.
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $pre$ begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is null then
    raise exception 'ROLLBACK R1 REFUSED: 20260930239000 is not applied (fn_mfin_create_ar_invoice_core is missing).';
  end if;
  raise notice 'ROLLBACK PREFLIGHT PASSED.';
end $pre$;

-- PART 7 — wrappers out, cores back under their public names
drop function if exists mfin.fn_mfin_create_ar_invoice(jsonb, jsonb);
drop function if exists mfin.fn_mfin_create_ap_invoice(jsonb, jsonb);
drop function if exists mfin.fn_mfin_create_receipt(jsonb);
drop function if exists mfin.fn_mfin_create_payment(jsonb);
drop function if exists mfin.fn_mfin_create_manual_journal(jsonb, jsonb);
alter function mfin.fn_mfin_create_ar_invoice_core(jsonb, jsonb) rename to fn_mfin_create_ar_invoice;
alter function mfin.fn_mfin_create_ap_invoice_core(jsonb, jsonb) rename to fn_mfin_create_ap_invoice;
alter function mfin.fn_mfin_create_receipt_core(jsonb) rename to fn_mfin_create_receipt;
alter function mfin.fn_mfin_create_payment_core(jsonb) rename to fn_mfin_create_payment;
alter function mfin.fn_mfin_create_manual_journal_core(jsonb, jsonb) rename to fn_mfin_create_manual_journal;
-- ACL order as the original (postgres, authenticated, service_role).
do $acl$
declare f text;
begin
  foreach f in array array['mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)','mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)',
                           'mfin.fn_mfin_create_receipt(jsonb)','mfin.fn_mfin_create_payment(jsonb)','mfin.fn_mfin_create_manual_journal(jsonb,jsonb)'] loop
    execute format('revoke all on function %s from service_role', f);
    execute format('grant execute on function %s to authenticated', f);
    execute format('grant execute on function %s to service_role', f);
  end loop;
end $acl$;
drop function if exists mfin.fn_mfin_request_claim(text, uuid);
drop function if exists mfin.fn_mfin_request_complete(text, uuid, jsonb);
drop function if exists mfin.fn_mfin_request_key(jsonb);
drop table if exists mfin.document_request;

-- PART 8 — batch allocation, as 20260930233000 wrote it
-- All or nothing: each item goes through the reviewed single-allocation RPC.
create or replace function mfin.fn_mfin_allocate_receipt_many(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_item jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['receiptId','allocationDate','allocations'], 'The allocation batch');
  if jsonb_typeof(p_payload->'allocations') <> 'array' or jsonb_array_length(p_payload->'allocations') = 0 then
    raise exception 'At least one allocation is required.' using errcode = 'invalid_parameter_value';
  end if;
  for v_item in select * from jsonb_array_elements(p_payload->'allocations') loop
    perform mfin.fn_mfin_assert_payload_keys(v_item, array['arInvoiceId','allocationAmount'], 'An allocation');
    v_out := v_out || jsonb_build_array(mfin.fn_mfin_allocate_receipt(jsonb_build_object(
      'receiptId', p_payload->>'receiptId', 'arInvoiceId', v_item->>'arInvoiceId',
      'allocationAmount', v_item->>'allocationAmount', 'allocationDate', p_payload->>'allocationDate')));
  end loop;
  return jsonb_build_object('allocations', v_out);
end $$;

create or replace function mfin.fn_mfin_allocate_payment_many(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_item jsonb; v_out jsonb := '[]'::jsonb;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['paymentId','allocationDate','allocations'], 'The allocation batch');
  if jsonb_typeof(p_payload->'allocations') <> 'array' or jsonb_array_length(p_payload->'allocations') = 0 then
    raise exception 'At least one allocation is required.' using errcode = 'invalid_parameter_value';
  end if;
  for v_item in select * from jsonb_array_elements(p_payload->'allocations') loop
    perform mfin.fn_mfin_assert_payload_keys(v_item, array['apInvoiceId','allocationAmount'], 'An allocation');
    v_out := v_out || jsonb_build_array(mfin.fn_mfin_allocate_payment(jsonb_build_object(
      'paymentId', p_payload->>'paymentId', 'apInvoiceId', v_item->>'apInvoiceId',
      'allocationAmount', v_item->>'allocationAmount', 'allocationDate', p_payload->>'allocationDate')));
  end loop;
  return jsonb_build_object('allocations', v_out);
end $$;

-- PART 6
alter table mfin.journal_entry_line drop constraint if exists journal_entry_line_amounts_chk;

-- PART 5
drop trigger if exists trg_mfin_ar_invoice_header_guard on mfin.ar_invoice;
drop trigger if exists trg_mfin_ap_invoice_header_guard on mfin.ap_invoice;
drop trigger if exists trg_mfin_ar_invoice_line_guard on mfin.ar_invoice_line;
drop trigger if exists trg_mfin_ap_invoice_line_guard on mfin.ap_invoice_line;
drop trigger if exists trg_mfin_receipt_guard on mfin.receipt;
drop trigger if exists trg_mfin_payment_guard on mfin.payment;
drop function if exists mfin.fn_mfin_document_header_guard();
drop function if exists mfin.fn_mfin_document_line_guard();
drop function if exists mfin.fn_mfin_settlement_guard();

-- PART 4
drop policy if exists mfin_service_item_select on mfin.service_item;
drop policy if exists mfin_service_item_insert on mfin.service_item;
drop policy if exists mfin_service_item_update on mfin.service_item;
drop policy if exists mfin_legal_entity_currency_select on mfin.legal_entity_currency;
drop policy if exists mfin_legal_entity_currency_insert on mfin.legal_entity_currency;
drop policy if exists mfin_legal_entity_currency_update on mfin.legal_entity_currency;
revoke insert, update on mfin.service_item from authenticated;
revoke insert, update on mfin.legal_entity_currency from authenticated;
drop trigger if exists trg_mfin_service_item_guard on mfin.service_item;
drop trigger if exists trg_mfin_legal_entity_currency_guard on mfin.legal_entity_currency;
drop function if exists mfin.fn_mfin_service_item_guard();
drop function if exists mfin.fn_mfin_legal_entity_currency_guard();

-- PART 3
drop trigger if exists trg_mfin_normalize_customer on mfin.customer;
drop trigger if exists trg_mfin_normalize_vendor on mfin.vendor;
drop trigger if exists trg_mfin_normalize_project on mfin.project;
drop trigger if exists trg_mfin_normalize_payment_term on mfin.payment_term;
drop trigger if exists trg_mfin_normalize_service_item on mfin.service_item;
drop trigger if exists trg_mfin_account_hierarchy on mfin.account;
drop function if exists mfin.fn_mfin_normalize_master_data();
drop function if exists mfin.fn_mfin_account_hierarchy_guard();
alter table mfin.project drop constraint if exists project_dates_chk;
alter table mfin.project drop constraint if exists project_money_chk;
alter table mfin.payment_term drop constraint if exists payment_term_days_chk;

-- PART 2
drop index if exists mfin.account_chart_code_norm_uq;
drop index if exists mfin.customer_org_code_norm_uq;
drop index if exists mfin.vendor_org_code_norm_uq;
drop index if exists mfin.project_org_code_norm_uq;
drop index if exists mfin.payment_term_org_code_norm_uq;
drop index if exists mfin.service_item_chart_code_norm_uq;
drop index if exists mfin.legal_entity_currency_pair_uq;
drop index if exists mfin.legal_entity_currency_one_functional_uq;
drop index if exists mfin.receipt_entity_number_norm_uq;
drop index if exists mfin.payment_entity_number_norm_uq;
drop index if exists mfin.journal_entry_book_number_uq;
drop index if exists mfin.ap_invoice_vendor_ref_norm_uq;

-- PART 1
-- the import wrapper out, the unchanged body back under its public name and grants
drop function if exists mfin.fn_mfin_import_run(text, text, jsonb, boolean);
alter function mfin.fn_mfin_import_run_core(text, text, jsonb, boolean) rename to fn_mfin_import_run;
revoke all on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) from service_role;  -- re-granted below in the original order
grant execute on function mfin.fn_mfin_import_run(text, text, jsonb, boolean) to authenticated, service_role;
drop function if exists mfin.fn_mfin_import_context();
drop function if exists mfin.fn_mfin_norm_text(text);
drop function if exists mfin.fn_mfin_org_of_legal_entity(uuid);

-- PART 9 — deactivate (never delete) the interface and its grants; drop W9_STATUS
update admin.user_role ur set status = false
from admin.application_interface si where si.interface_id = ur.interface_id and si.interface_code = 'MFIN_ADM_SERVICE_ITEM';
update admin.role_interface_privilege rip set status = false
from admin.application_interface si where si.interface_id = rip.interface_id and si.interface_code = 'MFIN_ADM_SERVICE_ITEM';
update admin.application_interface set status = false, is_navigable = false where interface_code = 'MFIN_ADM_SERVICE_ITEM';
delete from admin.code_value where code_list_id in (select id from admin.code_list where list_code = 'W9_STATUS');
delete from admin.code_list where list_code = 'W9_STATUS';
drop function if exists mfin.fn_mfin_oob_code_value_spec();
alter function mfin.fn_mfin_oob_code_value_spec_base() rename to fn_mfin_oob_code_value_spec;
revoke all on function mfin.fn_mfin_oob_code_value_spec() from service_role;
grant execute on function mfin.fn_mfin_oob_code_value_spec() to authenticated;
grant execute on function mfin.fn_mfin_oob_code_value_spec() to service_role;

do $post$ begin
  if to_regprocedure('mfin.fn_mfin_create_ar_invoice_core(jsonb,jsonb)') is not null
     or to_regprocedure('mfin.fn_mfin_create_ar_invoice(jsonb,jsonb)') is null
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_create_receipt(jsonb)', 'execute') then
    raise exception 'ROLLBACK FAILED: the create RPCs are not back under their public names.';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'mfin' and tablename in ('service_item','legal_entity_currency') and permissive = 'PERMISSIVE')
     or exists (select 1 from pg_trigger where tgname like 'trg_mfin%guard' and tgname in ('trg_mfin_receipt_guard','trg_mfin_payment_guard'))
     or to_regclass('mfin.document_request') is not null
     or to_regclass('mfin.customer_org_code_norm_uq') is not null then
    raise exception 'ROLLBACK FAILED: something from 20260930239000 survives.';
  end if;
  raise notice 'ROLLBACK 20260930239000 COMPLETE.';
end $post$;
commit;

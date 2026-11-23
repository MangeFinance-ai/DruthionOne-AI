-- READ-ONLY verify for 20261109110000.
select exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ap_invoice' and column_name = 'one_time_supplier_name') as supplier_name_column,
       to_regprocedure('mfin.fn_mfin_ensure_other_vendor(jsonb)') is not null as ensure_function,
       (select count(*) from mfin.vendor where upper(btrim(vendor_code)) = 'OTHER') as other_vendors,
       (select count(*) from mfin.ap_invoice where one_time_supplier_name is not null) as one_time_bills;
-- Other bills that would block a rollback (same invoice number, different suppliers):
select i.legal_entity_id, i.vendor_invoice_number, count(*) from mfin.ap_invoice i join mfin.vendor v on v.id = i.vendor_id
where upper(btrim(v.vendor_code)) = 'OTHER' group by 1, 2 having count(*) > 1;

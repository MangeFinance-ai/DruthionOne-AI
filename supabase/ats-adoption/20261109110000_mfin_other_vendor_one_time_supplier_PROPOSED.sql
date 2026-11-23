-- 20261109110000 — MFIN bills: a default "Other" vendor per organization, and the real one-time supplier's name on the bill.
-- PROPOSED, NOT APPLIED.
--
-- Owner decision (2026-11-09): every organization can pick "Other" as the vendor on a bill, for a one-time supplier; the bill
-- records that supplier's name. Reuses mfin.vendor (no new table): the Other vendor is the organization's vendor with code
-- OTHER. One column is added to mfin.ap_invoice.
--
--   1. mfin.ap_invoice.one_time_supplier_name text (null for every ordinary bill; ≤ 200 characters).
--   2. The two "same vendor invoice number twice" unique indexes also key on that name, so two different one-time suppliers
--      may both send invoice "001" through Other, while the same supplier still cannot send it twice. For every ordinary
--      bill the name is null and the rule is exactly what it was.
--   3. A BEFORE INSERT trigger on ap_invoice requires the name when the vendor is OTHER and refuses it otherwise. The name
--      reaches the trigger through a transaction-local setting set by fn_mfin_create_ap_invoice, so the core create function
--      (fn_mfin_create_ap_invoice_core) and its payload allow-list are NOT changed.
--   4. fn_mfin_create_ap_invoice (the thin request-key wrapper from 20260930239000) accepts header key oneTimeSupplierName,
--      strips it before calling the core, and sets the setting.
--   5. mfin.fn_mfin_ensure_other_vendor(p_payload jsonb) — {legalEntityId} — returns the organization's OTHER vendor, creating
--      it on first use from the organization's own records: the legal entity's currency, its Accounts Payable account (2000),
--      the Due on Receipt term (else the shortest active term). Re-checks organization, forced password change and
--      MFIN_MO_INVOICE CREATE (the right needed to create a bill). Safe to call twice at once (unique vendor code).
-- Rollback: rollbacks/20261109110000_..._rollback.sql. Verify: 20261109110000_..._VERIFY.sql. Test: tests/mfin_other_vendor_pglite.mjs

begin;

do $pre$
declare v_def text;
begin
  if to_regclass('mfin.ap_invoice') is null or to_regclass('mfin.vendor') is null or to_regclass('mfin.payment_term') is null then
    raise exception 'OTHER_VENDOR_DRIFT: mfin.ap_invoice / vendor / payment_term missing. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'mfin' and table_name = 'ap_invoice' and column_name = 'one_time_supplier_name') then
    raise exception 'OTHER_VENDOR_ALREADY_APPLIED: ap_invoice.one_time_supplier_name exists. Nothing was changed.';
  end if;
  if (select indexdef from pg_indexes where schemaname = 'mfin' and indexname = 'ap_invoice_vendor_ref_norm_uq')
       is distinct from 'CREATE UNIQUE INDEX ap_invoice_vendor_ref_norm_uq ON mfin.ap_invoice USING btree (legal_entity_id, vendor_id, upper(btrim(vendor_invoice_number)))'
     or (select indexdef from pg_indexes where schemaname = 'mfin' and indexname = 'ap_invoice_entity_vendor_number_uq')
       is distinct from 'CREATE UNIQUE INDEX ap_invoice_entity_vendor_number_uq ON mfin.ap_invoice USING btree (legal_entity_id, vendor_id, vendor_invoice_number)' then
    raise exception 'OTHER_VENDOR_DRIFT: the vendor invoice number unique indexes are not as expected. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)') is null or to_regprocedure('mfin.fn_mfin_create_ap_invoice_core(jsonb,jsonb)') is null then
    raise exception 'OTHER_VENDOR_DRIFT: fn_mfin_create_ap_invoice / _core missing. Nothing was changed.';
  end if;
  v_def := pg_get_functiondef('mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)'::regprocedure);
  if (length(v_def) - length(replace(v_def, 'mfin.fn_mfin_create_ap_invoice_core(p_header - ''requestId'', p_lines)', '')))
       / length('mfin.fn_mfin_create_ap_invoice_core(p_header - ''requestId'', p_lines)') <> 2 or v_def not like '%fn_mfin_request_claim(''AP_INVOICE''%' then
    raise exception 'OTHER_VENDOR_DRIFT: fn_mfin_create_ap_invoice is no longer the request-key wrapper. Nothing was changed.';
  end if;
  if to_regprocedure('mfin.fn_mfin_account_by_code(uuid,uuid,text)') is null then
    raise exception 'OTHER_VENDOR_DRIFT: mfin.fn_mfin_account_by_code missing. Nothing was changed.';
  end if;
  if exists (select 1 from mfin.vendor where upper(btrim(vendor_code)) = 'OTHER') then
    raise notice 'Some organizations already have a vendor with code OTHER; it becomes their Other (one-time supplier) vendor: %',
      (select string_agg(organization_id::text || ' ' || vendor_name, ', ') from mfin.vendor where upper(btrim(vendor_code)) = 'OTHER');
  end if;
end $pre$;

-- 1. the supplier's name
alter table mfin.ap_invoice add column one_time_supplier_name text;
alter table mfin.ap_invoice add constraint ap_invoice_one_time_supplier_name_chk
  check (one_time_supplier_name is null or (length(btrim(one_time_supplier_name)) between 1 and 200));

-- 2. uniqueness per supplier, unchanged for ordinary bills
drop index mfin.ap_invoice_vendor_ref_norm_uq;
drop index mfin.ap_invoice_entity_vendor_number_uq;
create unique index ap_invoice_vendor_ref_norm_uq on mfin.ap_invoice
  (legal_entity_id, vendor_id, upper(btrim(vendor_invoice_number)), upper(btrim(coalesce(one_time_supplier_name, ''))));
create unique index ap_invoice_entity_vendor_number_uq on mfin.ap_invoice
  (legal_entity_id, vendor_id, vendor_invoice_number, coalesce(one_time_supplier_name, ''));

-- 3. the name is required for OTHER and only for OTHER
create function mfin.fn_mfin_ap_invoice_one_time_supplier()
returns trigger
language plpgsql
security definer
set search_path = mfin, pg_temp
as $$
declare v_name text := nullif(btrim(coalesce(current_setting('mfin.one_time_supplier_name', true), '')), ''); v_other boolean;
begin
  perform set_config('mfin.one_time_supplier_name', '', true);   -- one bill per setting
  new.one_time_supplier_name := nullif(btrim(coalesce(new.one_time_supplier_name, v_name, '')), '');
  select upper(btrim(v.vendor_code)) = 'OTHER' into v_other from mfin.vendor v where v.id = new.vendor_id;
  if coalesce(v_other, false) and new.one_time_supplier_name is null then
    raise exception 'Enter the supplier''s name: a bill from Other (one-time supplier) must say who it is from.' using errcode = '23514';
  end if;
  if not coalesce(v_other, false) and new.one_time_supplier_name is not null then
    raise exception 'A one-time supplier name is only for bills from the Other vendor.' using errcode = '23514';
  end if;
  return new;
end $$;
revoke all on function mfin.fn_mfin_ap_invoice_one_time_supplier() from public, anon, authenticated;
create trigger trg_mfin_ap_invoice_one_time_supplier before insert on mfin.ap_invoice
  for each row execute function mfin.fn_mfin_ap_invoice_one_time_supplier();

-- 4. the wrapper carries the name to the trigger (same body as 20260930239000 plus the two marked lines)
create or replace function mfin.fn_mfin_create_ap_invoice(p_header jsonb, p_lines jsonb)
returns uuid language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare v_key uuid := mfin.fn_mfin_request_key(p_header); v_prev jsonb; v_id uuid;
begin
  -- OTHER_VENDOR 20261109110000: the one-time supplier's name travels in a transaction-local setting, not in the core payload.
  perform set_config('mfin.one_time_supplier_name', coalesce(p_header->>'oneTimeSupplierName', ''), true);
  p_header := p_header - 'oneTimeSupplierName';
  if v_key is null then return mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines); end if;
  v_prev := mfin.fn_mfin_request_claim('AP_INVOICE', v_key);
  if v_prev is not null then return (v_prev->>'id')::uuid; end if;
  v_id := mfin.fn_mfin_create_ap_invoice_core(p_header - 'requestId', p_lines);
  perform mfin.fn_mfin_request_complete('AP_INVOICE', v_key, jsonb_build_object('id', v_id));
  return v_id;
end $$;
revoke all on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) from public, anon;
grant execute on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) to authenticated;

-- 5. the organization's Other vendor, created on first use
create function mfin.fn_mfin_ensure_other_vendor(p_payload jsonb)
returns uuid
language plpgsql
security definer
set search_path = mfin, admin, pg_temp
as $$
declare v_org bigint; v_le uuid; v_id uuid; v_ccy text; v_term uuid; v_ap uuid; v_actor uuid := auth.uid();
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array['legalEntityId'], 'The request');
  if v_actor is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if admin.fn_session_must_change_password() is true then raise exception 'Password change required.' using errcode = '42501'; end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.' using errcode = '42501'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MO_INVOICE'], 'CREATE') then
    raise exception 'You do not have permission to create bills in this organization.' using errcode = '42501';
  end if;

  select id into v_id from mfin.vendor where organization_id = v_org and upper(btrim(vendor_code)) = 'OTHER' and status = 'ACTIVE';
  if v_id is not null then return v_id; end if;
  if exists (select 1 from mfin.vendor where organization_id = v_org and upper(btrim(vendor_code)) = 'OTHER') then
    raise exception 'This organization''s Other vendor is inactive. Reactivate vendor OTHER under Money Out → Vendor.' using errcode = '23514';
  end if;

  v_le := nullif(p_payload->>'legalEntityId', '')::uuid;
  select le.functional_currency_code into v_ccy from mfin.legal_entity le
   where le.id = v_le and le.organization_id = v_org and le.status = 'ACTIVE';
  if v_ccy is null then raise exception 'Choose an active legal entity of this organization first.' using errcode = 'foreign_key_violation'; end if;
  v_ap := mfin.fn_mfin_account_by_code(v_le, null, '2000');
  if v_ap is null then raise exception 'This legal entity has no Accounts Payable account (2000); the Other vendor needs one.' using errcode = '23514'; end if;
  select id into v_term from mfin.payment_term where organization_id = v_org and status = 'ACTIVE'
   order by (upper(term_code) = 'DUE_ON_RECEIPT') desc, due_days, term_code limit 1;
  if v_term is null then raise exception 'This organization has no active payment term; the Other vendor needs one.' using errcode = '23514'; end if;

  insert into mfin.vendor (organization_id, legal_entity_id, vendor_code, vendor_name, vendor_description, default_currency_code,
                           payment_term_id, payable_account_id, is_1099, w9_status, status, created_by, updated_by)
  values (v_org, v_le, 'OTHER', 'Other (one-time supplier)', 'Bills from one-time suppliers. Each bill records the supplier''s name.',
          v_ccy, v_term, v_ap, false, 'NOT_REQUIRED', 'ACTIVE', v_actor, v_actor)
  on conflict do nothing
  returning id into v_id;
  if v_id is null then   -- someone else created it a moment ago
    select id into v_id from mfin.vendor where organization_id = v_org and upper(btrim(vendor_code)) = 'OTHER';
  end if;
  return v_id;
end $$;
revoke all on function mfin.fn_mfin_ensure_other_vendor(jsonb) from public, anon;
grant execute on function mfin.fn_mfin_ensure_other_vendor(jsonb) to authenticated;

do $post$
begin
  if (select count(*) from pg_indexes where schemaname = 'mfin' and indexname in ('ap_invoice_vendor_ref_norm_uq', 'ap_invoice_entity_vendor_number_uq')
        and indexdef like '%one_time_supplier_name%') <> 2 then
    raise exception 'OTHER_VENDOR_POSTCHECK: the unique indexes were not rebuilt. Rolled back.';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'trg_mfin_ap_invoice_one_time_supplier') then
    raise exception 'OTHER_VENDOR_POSTCHECK: the supplier-name trigger is missing. Rolled back.';
  end if;
  if has_function_privilege('anon', 'mfin.fn_mfin_ensure_other_vendor(jsonb)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_ensure_other_vendor(jsonb)', 'EXECUTE')
     or has_function_privilege('anon', 'mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)', 'EXECUTE')
     or not has_function_privilege('authenticated', 'mfin.fn_mfin_create_ap_invoice(jsonb,jsonb)', 'EXECUTE') then
    raise exception 'OTHER_VENDOR_POSTCHECK: execute grants are wrong. Rolled back.';
  end if;
end $post$;

notify pgrst, 'reload schema';
commit;

-- Druthion One -- STAGE 4h of the admin.app_user decommissioning: MFIN on Auth UUIDs. (docs/APP-USER-DECOMMISSION-PLAN.md)
--   * the 12 MFIN functions that began with mfin.fn_mfin_is_active_app_user() now call admin.fn_session_account_usable() (Auth account usable) -- bodies otherwise unchanged;
--   * mfin.fn_mfin_privileged_orgs resolves the caller by auth.uid() (memberships/roles by auth_user_id, global ADMIN by the UUID predicate);
--   * mfin.fn_mfin_system_actor picks an ACTIVE employee's Auth identity (this organization, else its tenant root, else the provider) instead of an app_user;
--   * mfin.fn_mfin_posting_batch_json names the poster from the employee record (admin.fn_display_name_for).
begin;
do $pre$ begin
  if to_regprocedure('admin.fn_session_account_usable()') is null or to_regprocedure('admin.fn_display_name_for(uuid,bigint)') is null then raise exception '20261007210000 requires migration 20261007130000. Nothing was changed.'; end if;
end $pre$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_allocate_payment(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_payment_id uuid; v_invoice_id uuid; v_amount numeric; v_date date;
  v_p record; v_i record;
  v_applied numeric; v_remaining numeric; v_paid numeric; v_outstanding numeric;
  v_alloc_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array[
    'paymentId','apInvoiceId','allocationAmount','allocationDate'], 'The allocation');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MO_PAYMENT'], 'CREATE') then
    raise exception 'You do not have permission to apply vendor payments in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  v_payment_id := nullif(p_payload->>'paymentId','')::uuid;
  v_invoice_id := nullif(p_payload->>'apInvoiceId','')::uuid;
  v_date       := nullif(p_payload->>'allocationDate','')::date;
  if v_payment_id is null then raise exception 'A payment is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_invoice_id is null then raise exception 'An AP invoice is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_date is null then raise exception 'An allocation date is required.' using errcode = 'null_value_not_allowed'; end if;
  v_amount := mfin.fn_mfin_settlement_amount(p_payload->>'allocationAmount', 'The allocation amount');

  select p.id, p.organization_id, p.legal_entity_id, p.vendor_id, p.accounting_book_id,
         p.transaction_currency_code, p.functional_currency_code, p.transaction_amount, p.status
    into v_p
  from mfin.payment p where p.id = v_payment_id for update;
  if v_p.id is null then
    raise exception 'That payment does not exist.' using errcode = 'foreign_key_violation';
  end if;

  select i.id, i.organization_id, i.legal_entity_id, i.vendor_id, i.accounting_book_id,
         i.transaction_currency_code, i.functional_currency_code, i.total_txn_amount, i.status
    into v_i
  from mfin.ap_invoice i where i.id = v_invoice_id for update;
  if v_i.id is null then
    raise exception 'That AP invoice does not exist.' using errcode = 'foreign_key_violation';
  end if;

  if v_p.organization_id <> v_org or v_i.organization_id <> v_org then
    raise exception 'The payment or the invoice belongs to a different organization.'
      using errcode = 'insufficient_privilege';
  end if;
  if coalesce(v_p.status,'') <> 'ACTIVE' then raise exception 'That payment is not active.'; end if;
  if coalesce(v_i.status,'') <> 'ACTIVE' then raise exception 'That invoice is not active.'; end if;
  if v_p.legal_entity_id <> v_i.legal_entity_id then
    raise exception 'A payment may only settle a bill of the same legal entity.'
      using errcode = 'insufficient_privilege';
  end if;
  if v_p.accounting_book_id <> v_i.accounting_book_id then
    raise exception 'A payment may only settle a bill in the same accounting book.'
      using errcode = 'insufficient_privilege';
  end if;
  if v_p.vendor_id <> v_i.vendor_id then
    raise exception 'This payment is to a different vendor than the bill.'
      using errcode = 'insufficient_privilege';
  end if;
  if v_p.transaction_currency_code <> v_i.transaction_currency_code
     or v_p.functional_currency_code <> v_i.functional_currency_code then
    raise exception 'Currency mismatch: the payment is in %/% and the bill is in %/%.',
      v_p.transaction_currency_code, v_p.functional_currency_code,
      v_i.transaction_currency_code, v_i.functional_currency_code
      using errcode = 'feature_not_supported';
  end if;

  select coalesce(sum(pa.allocated_txn_amount), 0) into v_applied
  from mfin.payment_allocation pa
  where pa.payment_id = v_payment_id and pa.status = 'ACTIVE';
  v_remaining := v_p.transaction_amount - v_applied;
  if v_amount > v_remaining then
    raise exception 'That is more than this payment has left to apply. Payment total %, already applied %, remaining %.',
      v_p.transaction_amount, v_applied, v_remaining
      using errcode = 'invalid_parameter_value';
  end if;

  select coalesce(sum(pa.allocated_txn_amount), 0) into v_paid
  from mfin.payment_allocation pa
  where pa.ap_invoice_id = v_invoice_id and pa.status = 'ACTIVE';
  v_outstanding := v_i.total_txn_amount - v_paid;
  if v_amount > v_outstanding then
    raise exception 'That is more than this bill has outstanding. Bill total %, already paid %, outstanding %.',
      v_i.total_txn_amount, v_paid, v_outstanding
      using errcode = 'invalid_parameter_value';
  end if;

  insert into mfin.payment_allocation (
    payment_id, ap_invoice_id, allocated_txn_amount, allocated_func_amount,
    allocation_date, status, created_at, created_by, updated_at, updated_by)
  values (
    v_payment_id, v_invoice_id, v_amount, v_amount,
    v_date, 'ACTIVE', now(), auth.uid(), now(), auth.uid())
  returning id into v_alloc_id;

  perform mfin.fn_mfin_recompute_ap_invoice_settlement(v_invoice_id);

  select i.paid_txn_amount, i.outstanding_txn_amount into v_paid, v_outstanding
  from mfin.ap_invoice i where i.id = v_invoice_id;

  return jsonb_build_object(
    'allocationId',        v_alloc_id,
    'apInvoiceId',         v_invoice_id,
    'invoicePaid',         v_paid::text,
    'invoiceOutstanding',  v_outstanding::text,
    'paymentId',           v_payment_id,
    'paymentApplied',      (v_applied + v_amount)::text,
    'paymentUnapplied',    (v_p.transaction_amount - v_applied - v_amount)::text);
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_allocate_receipt(p_payload jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_receipt_id uuid; v_invoice_id uuid; v_amount numeric; v_date date;
  v_r record; v_i record;
  v_applied numeric; v_remaining numeric; v_paid numeric; v_outstanding numeric;
  v_alloc_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array[
    'receiptId','arInvoiceId','allocationAmount','allocationDate'], 'The allocation');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MI_PAYMENT'], 'CREATE') then
    raise exception 'You do not have permission to apply customer payments in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  v_receipt_id := nullif(p_payload->>'receiptId','')::uuid;
  v_invoice_id := nullif(p_payload->>'arInvoiceId','')::uuid;
  v_date       := nullif(p_payload->>'allocationDate','')::date;
  if v_receipt_id is null then raise exception 'A receipt is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_invoice_id is null then raise exception 'An AR invoice is required.' using errcode = 'null_value_not_allowed'; end if;
  if v_date is null then raise exception 'An allocation date is required.' using errcode = 'null_value_not_allowed'; end if;
  v_amount := mfin.fn_mfin_settlement_amount(p_payload->>'allocationAmount', 'The allocation amount');

  -- ── LOCK 1: the money row ────────────────────────────────────────────────
  select r.id, r.organization_id, r.legal_entity_id, r.customer_id, r.accounting_book_id,
         r.transaction_currency_code, r.functional_currency_code, r.transaction_amount, r.status
    into v_r
  from mfin.receipt r where r.id = v_receipt_id for update;
  if v_r.id is null then
    raise exception 'That receipt does not exist.' using errcode = 'foreign_key_violation';
  end if;

  -- ── LOCK 2: the invoice ──────────────────────────────────────────────────
  select i.id, i.organization_id, i.legal_entity_id, i.customer_id, i.accounting_book_id,
         i.transaction_currency_code, i.functional_currency_code, i.total_txn_amount, i.status
    into v_i
  from mfin.ar_invoice i where i.id = v_invoice_id for update;
  if v_i.id is null then
    raise exception 'That AR invoice does not exist.' using errcode = 'foreign_key_violation';
  end if;

  -- ── Invariants, all under the locks ──────────────────────────────────────
  if v_r.organization_id <> v_org or v_i.organization_id <> v_org then
    raise exception 'The receipt or the invoice belongs to a different organization.'
      using errcode = 'insufficient_privilege';
  end if;
  if coalesce(v_r.status,'') <> 'ACTIVE' then raise exception 'That receipt is not active.'; end if;
  if coalesce(v_i.status,'') <> 'ACTIVE' then raise exception 'That invoice is not active.'; end if;
  if v_r.legal_entity_id <> v_i.legal_entity_id then
    raise exception 'A receipt may only settle an invoice of the same legal entity.'
      using errcode = 'insufficient_privilege';
  end if;
  if v_r.accounting_book_id <> v_i.accounting_book_id then
    raise exception 'A receipt may only settle an invoice in the same accounting book.'
      using errcode = 'insufficient_privilege';
  end if;
  -- ⚠️ THE ONE THAT MATTERS MOST TO A CUSTOMER. One customer's money must never
  --    settle another customer's debt, even inside one tenant and one entity.
  if v_r.customer_id <> v_i.customer_id then
    raise exception 'This receipt is from a different customer than the invoice.'
      using errcode = 'insufficient_privilege';
  end if;
  if v_r.transaction_currency_code <> v_i.transaction_currency_code
     or v_r.functional_currency_code <> v_i.functional_currency_code then
    raise exception 'Currency mismatch: the receipt is in %/% and the invoice is in %/%.',
      v_r.transaction_currency_code, v_r.functional_currency_code,
      v_i.transaction_currency_code, v_i.functional_currency_code
      using errcode = 'feature_not_supported';
  end if;
  -- ⚠️ NO accounting-period equality check. A payment received in April against
  --    a March invoice is ordinary, not an error, and there is no period-close
  --    gate in this product to make the restriction meaningful. Imposing one
  --    would be a guessed rule that rejects correct data.

  -- ── Parent remaining, recomputed from the rows ───────────────────────────
  select coalesce(sum(ra.allocated_txn_amount), 0) into v_applied
  from mfin.receipt_allocation ra
  where ra.receipt_id = v_receipt_id and ra.status = 'ACTIVE';
  v_remaining := v_r.transaction_amount - v_applied;
  if v_amount > v_remaining then
    raise exception 'That is more than this receipt has left to apply. Receipt total %, already applied %, remaining %.',
      v_r.transaction_amount, v_applied, v_remaining
      using errcode = 'invalid_parameter_value';
  end if;

  -- ── Invoice outstanding, recomputed from the rows ────────────────────────
  select coalesce(sum(ra.allocated_txn_amount), 0) into v_paid
  from mfin.receipt_allocation ra
  where ra.ar_invoice_id = v_invoice_id and ra.status = 'ACTIVE';
  v_outstanding := v_i.total_txn_amount - v_paid;
  if v_amount > v_outstanding then
    raise exception 'That is more than this invoice has outstanding. Invoice total %, already paid %, outstanding %.',
      v_i.total_txn_amount, v_paid, v_outstanding
      using errcode = 'invalid_parameter_value';
  end if;

  insert into mfin.receipt_allocation (
    receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount,
    allocation_date, status, created_at, created_by, updated_at, updated_by)
  values (
    v_receipt_id, v_invoice_id, v_amount,
    -- Equal by construction under the same-currency guard above.
    v_amount,
    v_date, 'ACTIVE', now(), auth.uid(), now(), auth.uid())
  returning id into v_alloc_id;

  perform mfin.fn_mfin_recompute_ar_invoice_settlement(v_invoice_id);

  -- Read back from the invoice the recompute just wrote, so the caller renders
  -- persisted state rather than its own arithmetic.
  select i.paid_txn_amount, i.outstanding_txn_amount into v_paid, v_outstanding
  from mfin.ar_invoice i where i.id = v_invoice_id;

  return jsonb_build_object(
    'allocationId',        v_alloc_id,
    'arInvoiceId',         v_invoice_id,
    'invoicePaid',         v_paid::text,
    'invoiceOutstanding',  v_outstanding::text,
    'receiptId',           v_receipt_id,
    'receiptApplied',      (v_applied + v_amount)::text,
    'receiptUnapplied',    (v_r.transaction_amount - v_applied - v_amount)::text);
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_create_ap_invoice_core(p_header jsonb, p_lines jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_le uuid; v_vend uuid; v_book uuid; v_period uuid; v_term uuid;
  v_fy uuid; v_func_ccy text; v_txn_ccy text; v_vendor_number text;
  v_inv_date date; v_due_date date;
  v_id uuid; v_internal text; v_line jsonb; v_i int := 0;
  v_qty numeric; v_price numeric; v_tax numeric; v_desc text; v_proj uuid; v_acct uuid;
  v_sub numeric; v_tax_total numeric; v_total numeric;
  -- ⚠️ THE ACTOR, RESOLVED ONCE, BEFORE ANY FINANCIAL ROW IS WRITTEN.
  --    See the migration header for why this is a local rather than three
  --    separate calls to the session's identity function.
  v_actor uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array[
    'legalEntityId','vendorId','accountingBookId','accountingPeriodId','paymentTermId',
    'vendorInvoiceNumber','invoiceDate','dueDate','transactionCurrencyCode'], 'The invoice header');

  v_actor := auth.uid();
  if v_actor is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MO_INVOICE'], 'CREATE') then
    raise exception 'You do not have permission to create vendor invoices in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  v_le     := nullif(p_header->>'legalEntityId','')::uuid;
  v_vend   := nullif(p_header->>'vendorId','')::uuid;
  v_book   := nullif(p_header->>'accountingBookId','')::uuid;
  v_period := nullif(p_header->>'accountingPeriodId','')::uuid;
  v_term   := nullif(p_header->>'paymentTermId','')::uuid;
  v_vendor_number := nullif(btrim(coalesce(p_header->>'vendorInvoiceNumber','')),'');
  v_inv_date := nullif(p_header->>'invoiceDate','')::date;
  v_due_date := nullif(p_header->>'dueDate','')::date;
  v_txn_ccy  := nullif(p_header->>'transactionCurrencyCode','');

  if v_vendor_number is null then raise exception 'The vendor''s own invoice number is required.'; end if;
  if v_inv_date is null then raise exception 'An invoice date is required.'; end if;
  if v_due_date is null then raise exception 'A due date is required.'; end if;

  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'legal entity',      v_le);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'vendor',            v_vend);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting book',   v_book);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting period', v_period);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term',      v_term);

  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = v_period;
  if v_fy is null then raise exception 'The selected accounting period has no fiscal year.'; end if;

  select ab.functional_currency_code into v_func_ccy
  from mfin.accounting_book ab where ab.id = v_book;
  if v_func_ccy is null then raise exception 'The selected accounting book has no functional currency.'; end if;
  if v_txn_ccy is not null and v_txn_ccy <> v_func_ccy then
    raise exception 'Foreign-currency invoices are not supported yet. This book reports in %, and no exchange-rate source exists.', v_func_ccy
      using errcode = 'feature_not_supported';
  end if;
  v_txn_ccy := v_func_ccy;

  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'An invoice needs at least one line.' using errcode = 'invalid_parameter_value';
  end if;

  v_internal := mfin.fn_mfin_issue_document_number(v_org, v_le, 'AP_INVOICE', v_fy);

  insert into mfin.ap_invoice (
    organization_id, legal_entity_id, vendor_id, accounting_book_id, accounting_period_id,
    payment_term_id, vendor_invoice_number, internal_document_number, invoice_date, due_date,
    transaction_currency_code, functional_currency_code,
    exchange_rate, exchange_rate_date, exchange_rate_source,
    subtotal_txn_amount, tax_txn_amount, total_txn_amount, total_func_amount,
    paid_txn_amount, outstanding_txn_amount,
    status_code, approval_status, match_status, status, posted_journal_entry_id,
    created_at, created_by, updated_at, updated_by)
  values (
    v_org, v_le, v_vend, v_book, v_period,
    v_term, v_vendor_number, v_internal, v_inv_date, v_due_date,
    v_txn_ccy, v_func_ccy,
    1, v_inv_date, 'SAME_CURRENCY',
    0, 0, 0, 0,
    0, 0,
    -- ⚠️ Sentinels, not workflow. NOT_REQUIRED / NOT_APPLICABLE say plainly that
    --    Stage 2B has no approval and no matching, which is more honest than a
    --    NULL that could be read as "not yet determined".
    'DRAFT', 'NOT_REQUIRED', 'NOT_APPLICABLE', 'ACTIVE', null,
    now(), v_actor, now(), v_actor)
  returning id into v_id;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array[
      'description','quantity','unitPrice','taxAmount','projectId','expenseOrAssetAccountId'],
      'An invoice line');
    v_i := v_i + 1;
    v_desc  := nullif(v_line->>'description','');
    v_qty   := nullif(v_line->>'quantity','')::numeric;
    v_price := nullif(v_line->>'unitPrice','')::numeric;
    v_tax   := coalesce(nullif(v_line->>'taxAmount','')::numeric, 0);
    v_proj  := nullif(v_line->>'projectId','')::uuid;
    v_acct  := nullif(v_line->>'expenseOrAssetAccountId','')::uuid;

    if v_desc is null then raise exception 'Line % needs a description.', v_i; end if;
    if v_qty is null then raise exception 'Line % needs a quantity (a flat fee is quantity 1).', v_i; end if;
    if v_price is null then raise exception 'Line % needs a unit price.', v_i; end if;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj);
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);

    insert into mfin.ap_invoice_line (
      ap_invoice_id, line_number, description, quantity, unit_price,
      line_amount, tax_amount, project_id, expense_or_asset_account_id,
      tax_category_id, tax_rate_id, line_purpose, status,
      -- ⚠️ THE FOUR COLUMNS THIS INSERT USED TO OMIT. See the migration header.
      created_at, created_by, updated_at, updated_by)
    values (
      v_id, v_i, v_desc, v_qty, v_price,
      v_qty * v_price, v_tax, v_proj, v_acct,
      null, null,
      -- ⚠️ EXPLICIT NULL, never omitted. If a DEFAULT were ever added to this
      --    column, omitting it would let the default fire and assert a
      --    classification nobody made. Measured: omitted stored 'STANDARD',
      --    explicit NULL stored NULL.
      null,
      'ACTIVE',
      -- ⚠️ THE SAME ACTOR AS THE HEADER, BY CONSTRUCTION. See the AR twin.
      now(), v_actor, now(), v_actor);
  end loop;

  select coalesce(sum(l.line_amount), 0), coalesce(sum(l.tax_amount), 0)
    into v_sub, v_tax_total
  from mfin.ap_invoice_line l where l.ap_invoice_id = v_id;
  v_total := v_sub + v_tax_total;

  update mfin.ap_invoice
     set subtotal_txn_amount = v_sub, tax_txn_amount = v_tax_total,
         total_txn_amount = v_total, total_func_amount = v_total,
         paid_txn_amount = 0, outstanding_txn_amount = v_total
   where id = v_id;

  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_create_ar_invoice_core(p_header jsonb, p_lines jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_le uuid; v_cust uuid; v_book uuid; v_period uuid; v_term uuid;
  v_fy uuid; v_func_ccy text; v_txn_ccy text;
  v_inv_date date; v_due_date date;
  v_id uuid; v_number text; v_line jsonb; v_i int := 0;
  v_qty numeric; v_price numeric; v_tax numeric; v_desc text; v_proj uuid; v_acct uuid;
  v_sub numeric; v_tax_total numeric; v_total numeric;
  -- ⚠️ THE ACTOR, RESOLVED ONCE, BEFORE ANY FINANCIAL ROW IS WRITTEN.
  --    See the migration header for why this is a local rather than three
  --    separate calls to the session's identity function.
  v_actor uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array[
    'legalEntityId','customerId','accountingBookId','accountingPeriodId','paymentTermId',
    'invoiceDate','dueDate','transactionCurrencyCode'], 'The invoice header');

  -- ── Identity and authority. RLS is not running in here. ───────────────────
  v_actor := auth.uid();
  if v_actor is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ SINGLE-ELEMENT ARRAY. fn_has_interface_privilege_in_org ORs its array, so
  --    naming a Money Out code alongside this one would let a Money Out grant
  --    create customer invoices. Stage 2A forbids exactly that.
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MI_INVOICE'], 'CREATE') then
    raise exception 'You do not have permission to create customer invoices in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  -- ── Header fields ────────────────────────────────────────────────────────
  v_le     := nullif(p_header->>'legalEntityId','')::uuid;
  v_cust   := nullif(p_header->>'customerId','')::uuid;
  v_book   := nullif(p_header->>'accountingBookId','')::uuid;
  v_period := nullif(p_header->>'accountingPeriodId','')::uuid;
  v_term   := nullif(p_header->>'paymentTermId','')::uuid;
  v_inv_date := nullif(p_header->>'invoiceDate','')::date;
  v_due_date := nullif(p_header->>'dueDate','')::date;
  v_txn_ccy  := nullif(p_header->>'transactionCurrencyCode','');

  if v_inv_date is null then raise exception 'An invoice date is required.'; end if;
  if v_due_date is null then raise exception 'A due date is required.'; end if;

  -- ⚠️ EVERY TENANT FK, EXPLICITLY. This block is the one that exists because
  --    fn_save_role_grants did not have it.
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'legal entity',      v_le);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'customer',          v_cust);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting book',   v_book);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting period', v_period);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term',      v_term);

  -- ⚠️ NO OPEN/CLOSED GATE on the period. No authoritative status vocabulary
  --    exists, and a gate on a guessed value fails OPEN -- any code that is not
  --    literally 'CLOSED' would sail through, which is worse than no gate
  --    because someone would rely on it.
  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = v_period;
  if v_fy is null then raise exception 'The selected accounting period has no fiscal year.'; end if;

  -- ── Currency: functional only ────────────────────────────────────────────
  select ab.functional_currency_code into v_func_ccy
  from mfin.accounting_book ab where ab.id = v_book;
  if v_func_ccy is null then
    raise exception 'The selected accounting book has no functional currency.';
  end if;
  if v_txn_ccy is not null and v_txn_ccy <> v_func_ccy then
    raise exception 'Foreign-currency invoices are not supported yet. This book reports in %, and no exchange-rate source exists.', v_func_ccy
      using errcode = 'feature_not_supported';
  end if;
  v_txn_ccy := v_func_ccy;

  -- ── Lines must exist before anything is written ──────────────────────────
  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'An invoice needs at least one line.' using errcode = 'invalid_parameter_value';
  end if;

  -- ⚠️ Number issued LAST among the validations. The row lock it takes is held
  --    to COMMIT either way, but a payload that was going to fail never touches
  --    the sequence -- so a rejected invoice cannot consume a number.
  v_number := mfin.fn_mfin_issue_document_number(v_org, v_le, 'AR_INVOICE', v_fy);

  insert into mfin.ar_invoice (
    organization_id, legal_entity_id, customer_id, accounting_book_id, accounting_period_id,
    payment_term_id, invoice_number, invoice_date, due_date,
    transaction_currency_code, functional_currency_code,
    exchange_rate, exchange_rate_date, exchange_rate_source,
    subtotal_txn_amount, tax_txn_amount, total_txn_amount, total_func_amount,
    paid_txn_amount, outstanding_txn_amount,
    status_code, status, posted_journal_entry_id,
    created_at, created_by, updated_at, updated_by)
  values (
    v_org, v_le, v_cust, v_book, v_period,
    v_term, v_number, v_inv_date, v_due_date,
    v_txn_ccy, v_func_ccy,
    1, v_inv_date, 'SAME_CURRENCY',
    0, 0, 0, 0,
    0, 0,
    'DRAFT', 'ACTIVE', null,
    now(), v_actor, now(), v_actor)
  returning id into v_id;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    perform mfin.fn_mfin_assert_payload_keys(v_line, array[
      'description','quantity','unitPrice','taxAmount','projectId','revenueAccountId'],
      'An invoice line');
    v_i := v_i + 1;
    v_desc  := nullif(v_line->>'description','');
    v_qty   := nullif(v_line->>'quantity','')::numeric;
    v_price := nullif(v_line->>'unitPrice','')::numeric;
    v_tax   := coalesce(nullif(v_line->>'taxAmount','')::numeric, 0);
    v_proj  := nullif(v_line->>'projectId','')::uuid;
    v_acct  := nullif(v_line->>'revenueAccountId','')::uuid;

    if v_desc is null then raise exception 'Line % needs a description.', v_i; end if;
    -- ⚠️ quantity and unit_price are BOTH required. A flat fee is quantity 1 and
    --    unit_price = the fee; there is deliberately no separate flat-fee mode.
    if v_qty is null then raise exception 'Line % needs a quantity (a flat fee is quantity 1).', v_i; end if;
    if v_price is null then raise exception 'Line % needs a unit price.', v_i; end if;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'project', v_proj);
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account', v_acct);

    insert into mfin.ar_invoice_line (
      ar_invoice_id, line_number, description, quantity, unit_price,
      line_amount, tax_amount, project_id, revenue_account_id,
      tax_category_id, tax_rate_id, status,
      -- ⚠️ THE FOUR COLUMNS THIS INSERT USED TO OMIT. See the migration header.
      created_at, created_by, updated_at, updated_by)
    values (
      v_id, v_i, v_desc, v_qty, v_price,
      -- rounded by assignment to the column's own scale
      v_qty * v_price, v_tax, v_proj, v_acct,
      -- ⚠️ NULL, explicitly. Storing a rate FK beside a hand-entered tax amount
      --    would assert the amount was derived from that rate. Nothing checks
      --    it, so the row would be a claim nobody verified.
      null, null, 'ACTIVE',
      -- ⚠️ THE SAME ACTOR AS THE HEADER, BY CONSTRUCTION -- one local, read once
      --    above. A line whose author differs from its header's author would be
      --    a lie about a financial record that was written in one statement.
      now(), v_actor, now(), v_actor);
  end loop;

  select coalesce(sum(l.line_amount), 0), coalesce(sum(l.tax_amount), 0)
    into v_sub, v_tax_total
  from mfin.ar_invoice_line l where l.ar_invoice_id = v_id;
  v_total := v_sub + v_tax_total;

  update mfin.ar_invoice
     set subtotal_txn_amount = v_sub,
         tax_txn_amount      = v_tax_total,
         total_txn_amount    = v_total,
         -- same currency, rate 1
         total_func_amount   = v_total,
         paid_txn_amount     = 0,
         outstanding_txn_amount = v_total
   where id = v_id;

  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_create_payment_core(p_payload jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_le uuid; v_vend uuid; v_book uuid; v_period uuid; v_acct uuid;
  v_fy uuid; v_func_ccy text; v_txn_ccy text; v_method text; v_ref text;
  v_date date; v_amount numeric; v_number text; v_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array[
    'legalEntityId','vendorId','accountingBookId','accountingPeriodId',
    'paymentDate','transactionCurrencyCode','transactionAmount',
    'paymentMethodCode','bankOrCashAccountId','referenceNumber'], 'The payment');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MO_PAYMENT'], 'CREATE') then
    raise exception 'You do not have permission to record vendor payments in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  v_le     := nullif(p_payload->>'legalEntityId','')::uuid;
  v_vend   := nullif(p_payload->>'vendorId','')::uuid;
  v_book   := nullif(p_payload->>'accountingBookId','')::uuid;
  v_period := nullif(p_payload->>'accountingPeriodId','')::uuid;
  v_acct   := nullif(p_payload->>'bankOrCashAccountId','')::uuid;
  v_date   := nullif(p_payload->>'paymentDate','')::date;
  v_txn_ccy:= nullif(p_payload->>'transactionCurrencyCode','');
  v_method := nullif(btrim(coalesce(p_payload->>'paymentMethodCode','')),'');
  v_ref    := nullif(btrim(coalesce(p_payload->>'referenceNumber','')),'');

  if v_date is null then raise exception 'A payment date is required.'; end if;
  if v_method is null then raise exception 'A payment method is required.'; end if;

  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'legal entity',      v_le);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'vendor',            v_vend);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting book',   v_book);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting period', v_period);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account',           v_acct);

  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'accounting book',      v_book);
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'accounting period',    v_period);
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'bank or cash account', v_acct);
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'vendor',               v_vend);

  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = v_period;
  if v_fy is null then raise exception 'The selected accounting period has no fiscal year.'; end if;

  select ab.functional_currency_code into v_func_ccy
  from mfin.accounting_book ab where ab.id = v_book;
  if v_func_ccy is null then
    raise exception 'The selected accounting book has no functional currency.';
  end if;
  if v_txn_ccy is not null and v_txn_ccy <> v_func_ccy then
    raise exception 'Foreign-currency settlement is not supported yet. This book reports in %, and no exchange-rate source exists.', v_func_ccy
      using errcode = 'feature_not_supported';
  end if;
  v_txn_ccy := v_func_ccy;

  v_amount := mfin.fn_mfin_settlement_amount(p_payload->>'transactionAmount', 'The payment amount');

  v_number := mfin.fn_mfin_issue_document_number(v_org, v_le, 'AP_PAYMENT', v_fy);

  insert into mfin.payment (
    organization_id, legal_entity_id, vendor_id, accounting_book_id, accounting_period_id,
    payment_number, payment_date, reference_number,
    transaction_currency_code, functional_currency_code,
    exchange_rate, exchange_rate_date, exchange_rate_source,
    transaction_amount, functional_amount,
    payment_method_code, bank_or_cash_account_id,
    status_code, status, posted_journal_entry_id,
    created_at, created_by, updated_at, updated_by)
  values (
    v_org, v_le, v_vend, v_book, v_period,
    v_number, v_date, v_ref,
    v_txn_ccy, v_func_ccy,
    1, v_date, 'SAME_CURRENCY',
    v_amount, v_amount,
    v_method, v_acct,
    'DRAFT', 'ACTIVE', null,
    now(), auth.uid(), now(), auth.uid())
  returning id into v_id;

  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_create_receipt_core(p_payload jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_le uuid; v_cust uuid; v_book uuid; v_period uuid; v_acct uuid;
  v_fy uuid; v_func_ccy text; v_txn_ccy text; v_method text; v_ref text;
  v_date date; v_amount numeric; v_number text; v_id uuid;
begin
  -- ⚠️ An unknown key is REFUSED, not ignored. A client sending `receiptNumber`
  --    or `functionalAmount` has misunderstood the contract, and dropping the
  --    field silently lets it keep believing the value was honoured.
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array[
    'legalEntityId','customerId','accountingBookId','accountingPeriodId',
    'receiptDate','transactionCurrencyCode','transactionAmount',
    'paymentMethodCode','bankOrCashAccountId','referenceNumber'], 'The receipt');

  -- ── Identity and authority. RLS is not running in here. ───────────────────
  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ SINGLE-ELEMENT ARRAY, and it is MFIN_MI_PAYMENT.
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_MI_PAYMENT'], 'CREATE') then
    raise exception 'You do not have permission to record customer payments in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  v_le     := nullif(p_payload->>'legalEntityId','')::uuid;
  v_cust   := nullif(p_payload->>'customerId','')::uuid;
  v_book   := nullif(p_payload->>'accountingBookId','')::uuid;
  v_period := nullif(p_payload->>'accountingPeriodId','')::uuid;
  v_acct   := nullif(p_payload->>'bankOrCashAccountId','')::uuid;
  v_date   := nullif(p_payload->>'receiptDate','')::date;
  v_txn_ccy:= nullif(p_payload->>'transactionCurrencyCode','');
  v_method := nullif(btrim(coalesce(p_payload->>'paymentMethodCode','')),'');
  v_ref    := nullif(btrim(coalesce(p_payload->>'referenceNumber','')),'');

  if v_date is null then raise exception 'A receipt date is required.'; end if;
  if v_method is null then raise exception 'A payment method is required.'; end if;

  -- ── Tenant ownership, every FK, explicitly ───────────────────────────────
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'legal entity',      v_le);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'customer',          v_cust);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting book',   v_book);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'accounting period', v_period);
  perform mfin.fn_mfin_assert_tenant_fk(v_org, 'account',           v_acct);

  -- ── Legal-entity alignment. The check the invoice RPCs skip. ─────────────
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'accounting book',      v_book);
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'accounting period',    v_period);
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'bank or cash account', v_acct);
  perform mfin.fn_mfin_assert_entity_alignment(v_le, 'customer',             v_cust);

  select ap.fiscal_year_id into v_fy from mfin.accounting_period ap where ap.id = v_period;
  if v_fy is null then raise exception 'The selected accounting period has no fiscal year.'; end if;

  -- ── Currency: functional only, exactly as Stage 2B fixed it ──────────────
  select ab.functional_currency_code into v_func_ccy
  from mfin.accounting_book ab where ab.id = v_book;
  if v_func_ccy is null then
    raise exception 'The selected accounting book has no functional currency.';
  end if;
  if v_txn_ccy is not null and v_txn_ccy <> v_func_ccy then
    raise exception 'Foreign-currency settlement is not supported yet. This book reports in %, and no exchange-rate source exists.', v_func_ccy
      using errcode = 'feature_not_supported';
  end if;
  v_txn_ccy := v_func_ccy;

  v_amount := mfin.fn_mfin_settlement_amount(p_payload->>'transactionAmount', 'The receipt amount');

  -- ⚠️ Number issued LAST. The row lock it takes is held to COMMIT either way,
  --    but a payload that was going to fail never touches the sequence -- so a
  --    rejected receipt cannot consume a number.
  v_number := mfin.fn_mfin_issue_document_number(v_org, v_le, 'AR_RECEIPT', v_fy);

  insert into mfin.receipt (
    organization_id, legal_entity_id, customer_id, accounting_book_id, accounting_period_id,
    receipt_number, receipt_date, reference_number,
    transaction_currency_code, functional_currency_code,
    exchange_rate, exchange_rate_date, exchange_rate_source,
    transaction_amount, functional_amount,
    payment_method_code, bank_or_cash_account_id,
    status_code, status, posted_journal_entry_id,
    created_at, created_by, updated_at, updated_by)
  values (
    v_org, v_le, v_cust, v_book, v_period,
    v_number, v_date, v_ref,
    v_txn_ccy, v_func_ccy,
    1, v_date, 'SAME_CURRENCY',
    -- ⚠️ functional = transaction BY CONSTRUCTION under the same-currency guard.
    --    No rate is chosen because none is needed; the moment FX arrives, THIS
    --    is the line that has to change, and it is an accounting decision.
    v_amount, v_amount,
    v_method, v_acct,
    -- ⚠️ 'DRAFT' is the project's unposted-financial-document convention, the
    --    same value Stage 2B writes on a new invoice. It is NOT a settlement
    --    workflow state and is never client-supplied.
    'DRAFT', 'ACTIVE', null,
    now(), auth.uid(), now(), auth.uid())
  returning id into v_id;

  return v_id;
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_has_privilege(p_organization_id bigint, p_interface_codes text[], p_privilege_code text DEFAULT 'READ'::text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
  select admin.fn_session_account_usable()
     and mfin.fn_mfin_org_entitled(p_organization_id)
     and admin.fn_has_interface_privilege_in_org(p_organization_id, p_interface_codes, p_privilege_code)
$function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_post_pending_documents()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not mfin.fn_mfin_has_privilege(v_org, array['MFIN_ACC_BATCH'], 'CREATE') then
    raise exception 'You do not have permission to post documents in this organization.' using errcode = '42501';
  end if;
  return mfin.fn_mfin_post_pending_for_organization(v_org);
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_read_org(p_interface text)
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ ONE code, never an array of alternatives: the helper ORs its array.
  if not mfin.fn_mfin_has_privilege(v_org, array[p_interface], 'READ') then
    raise exception 'You do not have permission to view this in the current organization.' using errcode = '42501';
  end if;
  return v_org;
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_setup_organization()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_actor uuid := auth.uid(); v_org bigint; v_missing text;
begin
  if v_actor is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;

  select string_agg(code, ', ' order by code) into v_missing
  from (values ('MFIN_ADM_COA'), ('MFIN_ADM_PAYTERM'), ('MFIN_ADM_CODELIST'),
               ('MFIN_ADM_ENTITY'), ('MFIN_ADM_SEQUENCE')) as t(code)
  where not mfin.fn_mfin_has_privilege(v_org, array[t.code], 'CREATE');
  if v_missing is not null then
    raise exception 'You do not have permission to set up MFIN for this organization. Missing CREATE on: %.', v_missing
      using errcode = '42501';
  end if;

  return mfin.fn_mfin_provision_organization_defaults(v_org, v_actor);
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_setup_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare
  v_org bigint; v_app bigint; v_entitled boolean; v_le uuid; v_ccy text;
  v_books int; v_accounts int; v_terms int; v_seq int; v_periods int; v_general boolean;
  v_missing text[] := array[]::text[];
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;

  select application_id into v_app from admin.application where application_code = 'MFIN' and status = true;
  v_entitled := v_app is not null and coalesce(admin.fn_effective_organization_application(v_org, v_app), false)
                and v_org is distinct from admin.fn_provider_organization_id();

  select le.id, le.functional_currency_code into v_le, v_ccy from mfin.legal_entity le
  where le.organization_id = v_org and le.status = 'ACTIVE' order by le.created_at, le.id limit 1;

  select count(*) into v_books from mfin.accounting_book ab where ab.organization_id = v_org and ab.status = 'ACTIVE';
  select count(*) into v_accounts from mfin.account a join mfin.chart_of_accounts c on c.id = a.chart_of_accounts_id
   where c.organization_id = v_org and a.status = 'ACTIVE' and a.allow_posting;
  select count(*) into v_terms from mfin.payment_term pt where pt.organization_id = v_org and pt.status = 'ACTIVE';
  select count(*) into v_seq from mfin.document_sequence ds
    join mfin.fiscal_year fy on fy.id = ds.fiscal_year_id
   where ds.organization_id = v_org and ds.status = 'ACTIVE' and current_date between fy.start_date and fy.end_date;
  select count(*) into v_periods from mfin.accounting_period ap
    join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
    join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
   where fc.organization_id = v_org and current_date between ap.start_date and ap.end_date;
  select exists (select 1 from mfin.project p where p.organization_id = v_org and upper(p.project_code) = 'GENERAL')
    into v_general;

  if v_le is null then v_missing := array_append(v_missing, 'legal entity'::text); end if;
  if v_books = 0 then v_missing := array_append(v_missing, 'accounting book'::text); end if;
  if v_accounts = 0 then v_missing := array_append(v_missing, 'chart of accounts'::text); end if;
  if v_terms = 0 then v_missing := array_append(v_missing, 'payment terms'::text); end if;
  if v_periods = 0 then v_missing := array_append(v_missing, 'open accounting period for today'::text); end if;
  if v_seq < 4 then v_missing := array_append(v_missing, 'document numbering for this fiscal year'::text); end if;
  if not v_general then v_missing := array_append(v_missing, 'General project'::text); end if;

  return jsonb_build_object(
    'organizationId', v_org, 'entitled', v_entitled, 'ready', v_entitled and cardinality(v_missing) = 0,
    'functionalCurrency', v_ccy, 'legalEntityId', v_le, 'books', v_books, 'postableAccounts', v_accounts,
    'paymentTerms', v_terms, 'currentPeriods', v_periods, 'currentSequences', v_seq,
    'generalProject', v_general, 'missing', to_jsonb(v_missing),
    'canSetUp', mfin.fn_mfin_has_privilege(v_org, array['MFIN_ADM_ENTITY'], 'CREATE'));
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_write_org(p_interface text, p_privilege text)
 RETURNS bigint
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
declare v_org bigint;
begin
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '28000'; end if;
  if not admin.fn_session_account_usable() then
    raise exception 'No active app user for the current session.' using errcode = '42501';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not mfin.fn_mfin_has_privilege(v_org, array[p_interface], p_privilege) then
    raise exception 'You do not have permission to do this in the current organization.' using errcode = '42501';
  end if;
  return v_org;
end $function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_privileged_orgs(p_interface_codes text[], p_privilege_code text DEFAULT 'READ'::text)
 RETURNS bigint[]
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
  with me as (select auth.uid() as auth_user_id where admin.fn_auth_account_usable(auth.uid())),
  -- ⚠️ MATERIALIZED ON PURPOSE (20260930237000). Without it the planner pushes the
  --    two checks below into this union and runs them once per user_role ROW (one
  --    row per interface: 40+ for a tenant admin) — 270 ms instead of 5 ms per
  --    policy evaluation. Do not "simplify" this away.
  candidates as materialized (
    -- arms 1-2 of the oracle need a user_role row in the organization; arm 3
    -- (Platform Root) reaches every organization
    select distinct ur.organization_id from admin.user_role ur join me on me.auth_user_id = ur.auth_user_id where ur.status = true
    union
    select o.organization_id from admin.organization o, me where admin.fn_user_holds_admin_role(me.auth_user_id))
  select coalesce(array_agg(c.organization_id order by c.organization_id), '{}'::bigint[])
  from candidates c
  where mfin.fn_mfin_org_entitled(c.organization_id)
    and admin.fn_has_interface_privilege_in_org(c.organization_id, p_interface_codes, p_privilege_code)
$function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_system_actor(p_organization_id bigint)
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'wfo', 'pg_temp'
AS $function$
  -- The Auth identity MFIN stamps as the actor for system-driven writes: an ACTIVE employee of this organization, else of its tenant root, else of the provider --
  -- never a person picked by email, and never an identity whose Auth account is unusable or whose employment no longer permits access.
  select e.auth_user_id
  from wfo.wfo_employee e
  where e.auth_user_id is not null
    and admin.fn_employee_status_permits_access(e.employment_status)
    and admin.fn_auth_account_usable(e.auth_user_id)
    and e.organization_id in (p_organization_id, admin.fn_tenant_root_organization_id(p_organization_id), admin.fn_provider_organization_id())
  order by case e.organization_id
             when p_organization_id then 0
             when admin.fn_tenant_root_organization_id(p_organization_id) then 1
             else 2 end,
           e.created_at, e.employee_id
  limit 1
$function$;

CREATE OR REPLACE FUNCTION mfin.fn_mfin_posting_batch_json(p_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'mfin', 'admin', 'pg_temp'
AS $function$
  select jsonb_build_object(
    'id', pb.id, 'organizationId', pb.organization_id, 'accountingBookId', pb.accounting_book_id,
    'accountingBookLabel', ab.book_code, 'batchNumber', pb.batch_number, 'batchDate', pb.batch_date,
    'sourceModuleCode', pb.source_module_code, 'status', pb.status_code, 'postedAt', pb.posted_at,
    'postedBy', admin.fn_display_name_for(pb.posted_by, pb.organization_id),
    'entryCount', (select count(*) from mfin.journal_entry je where je.posting_batch_id = pb.id and je.status = 'ACTIVE'),
    'totalDebit', coalesce((select sum(l.debit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                            where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0),
    'totalCredit', coalesce((select sum(l.credit_amount) from mfin.journal_entry je join mfin.journal_entry_line l on l.journal_entry_id = je.id
                             where je.posting_batch_id = pb.id and je.status = 'ACTIVE' and l.status = 'ACTIVE'), 0))
  from mfin.posting_batch pb left join mfin.accounting_book ab on ab.id = pb.accounting_book_id
  where pb.id = p_id
$function$;

do $post$
begin
  if exists (select 1 from pg_proc p where p.pronamespace = 'mfin'::regnamespace and p.proname <> 'fn_mfin_is_active_app_user' and p.prosrc ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id') then
    raise exception '20261007210000 post-condition failed: an MFIN function still references the legacy identity.';
  end if;
end $post$;
commit;
notify pgrst, 'reload schema';

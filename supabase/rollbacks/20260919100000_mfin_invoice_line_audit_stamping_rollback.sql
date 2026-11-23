-- ============================================================================
-- ROLLBACK for 20260919100000_mfin_invoice_line_audit_stamping
--
-- Restores the two create-invoice function bodies exactly as
-- 20260914100000_mfin_invoice_write_contract.sql defined them: the header
-- stamped, the LINE INSERT OMITTING ALL FOUR AUDIT COLUMNS.
--
-- ⚠️ RUNNING THIS RE-INTRODUCES A LIVE DEFECT. Against the real
--    `mfin`, where `ar_invoice_line.created_by` is NOT NULL, the
--    restored function cannot create an invoice at all -- every attempt fails
--    with 23502 exactly as it did before the fix. That is the honest meaning of
--    "roll back this change", and it is stated here rather than discovered.
--
-- ⚠️ IT DOES NOT AND CANNOT UNDO ROWS. Invoice lines written while the fix was
--    in place keep the actor they were stamped with, which is correct: the
--    person who raised those invoices really was the person recorded. A
--    rollback that blanked them would destroy a true audit trail to restore a
--    broken one. Nothing here touches a row.
--
-- ⚠️ AND IT ALTERS NO TABLE, because the migration altered none. If the audit
--    columns on the line tables are NOT NULL, they were NOT NULL before the
--    migration too -- the migration never relaxed them, so there is nothing to
--    restore.
-- ============================================================================

-- ============================================================================
-- PART 1 -- PREFLIGHT.
-- ============================================================================
do $$
declare v_fns int; v_stamped int;
begin
  select count(*) into v_fns
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_create_ar_invoice', 'fn_mfin_create_ap_invoice')
    and pg_get_function_identity_arguments(p.oid) = 'p_header jsonb, p_lines jsonb';

  if v_fns <> 2 then
    raise exception
      'Expected exactly 2 create-invoice functions taking (p_header jsonb, p_lines jsonb); found %. '
      'There is nothing for this rollback to restore. Nothing was changed.', v_fns;
  end if;

  -- Report, rather than refuse. A rollback run over the ALREADY-rolled-back
  -- state must be a no-op, not an error -- that is what makes it re-runnable.
  select count(*) into v_stamped
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_create_ar_invoice', 'fn_mfin_create_ap_invoice')
    and p.prosrc ~ 'invoice_line[^;]*created_by';

  if v_stamped = 0 then
    raise notice 'Neither line insert stamps audit columns already: this rollback is a no-op.';
  else
    raise warning
      E'About to REMOVE audit stamping from % invoice line insert(s).\n'
      'Against a database where ar_invoice_line.created_by is NOT NULL, invoice creation will fail '
      'with 23502 after this runs. No row is touched; rows already stamped keep their actor.', v_stamped;
  end if;
end $$;

drop table if exists pg_temp.tmp_invoice_audit_rb_before;
create temporary table pg_temp.tmp_invoice_audit_rb_before as
select
  (select count(*) from mfin.ar_invoice_line where created_by is not null) as ar_lines_stamped,
  (select count(*) from mfin.ap_invoice_line where created_by is not null) as ap_lines_stamped,
  (select coalesce(string_agg(ic.table_name||'.'||ic.column_name||':'||ic.is_nullable, ',' order by ic.table_name, ic.column_name), '<none>')
     from information_schema.columns ic
    where ic.table_schema = 'mfin'
      and ic.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')) as nullability_before;

-- ============================================================================
-- PART 2 -- The original bodies, verbatim.
-- ============================================================================
create or replace function mfin.fn_mfin_create_ar_invoice(
  p_header jsonb, p_lines jsonb
)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare
  v_org bigint; v_le uuid; v_cust uuid; v_book uuid; v_period uuid; v_term uuid;
  v_fy uuid; v_func_ccy text; v_txn_ccy text;
  v_inv_date date; v_due_date date;
  v_id uuid; v_number text; v_line jsonb; v_i int := 0;
  v_qty numeric; v_price numeric; v_tax numeric; v_desc text; v_proj uuid; v_acct uuid;
  v_sub numeric; v_tax_total numeric; v_total numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array[
    'legalEntityId','customerId','accountingBookId','accountingPeriodId','paymentTermId',
    'invoiceDate','dueDate','transactionCurrencyCode'], 'The invoice header');

  -- ── Identity and authority. RLS is not running in here. ───────────────────
  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ SINGLE-ELEMENT ARRAY. fn_has_interface_privilege_in_org ORs its array, so
  --    naming a Money Out code alongside this one would let a Money Out grant
  --    create customer invoices. Stage 2A forbids exactly that.
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MI_INVOICE'], 'CREATE') then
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
    now(), auth.uid(), now(), auth.uid())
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
      tax_category_id, tax_rate_id, status)
    values (
      v_id, v_i, v_desc, v_qty, v_price,
      -- rounded by assignment to the column's own scale
      v_qty * v_price, v_tax, v_proj, v_acct,
      -- ⚠️ NULL, explicitly. Storing a rate FK beside a hand-entered tax amount
      --    would assert the amount was derived from that rate. Nothing checks
      --    it, so the row would be a claim nobody verified.
      null, null, 'ACTIVE');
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
end $$;

create or replace function mfin.fn_mfin_create_ap_invoice(
  p_header jsonb, p_lines jsonb
)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare
  v_org bigint; v_le uuid; v_vend uuid; v_book uuid; v_period uuid; v_term uuid;
  v_fy uuid; v_func_ccy text; v_txn_ccy text; v_vendor_number text;
  v_inv_date date; v_due_date date;
  v_id uuid; v_internal text; v_line jsonb; v_i int := 0;
  v_qty numeric; v_price numeric; v_tax numeric; v_desc text; v_proj uuid; v_acct uuid;
  v_sub numeric; v_tax_total numeric; v_total numeric;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_header, array[
    'legalEntityId','vendorId','accountingBookId','accountingPeriodId','paymentTermId',
    'vendorInvoiceNumber','invoiceDate','dueDate','transactionCurrencyCode'], 'The invoice header');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MO_INVOICE'], 'CREATE') then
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
    now(), auth.uid(), now(), auth.uid())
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
      tax_category_id, tax_rate_id, line_purpose, status)
    values (
      v_id, v_i, v_desc, v_qty, v_price,
      v_qty * v_price, v_tax, v_proj, v_acct,
      null, null,
      -- ⚠️ EXPLICIT NULL, never omitted. If a DEFAULT were ever added to this
      --    column, omitting it would let the default fire and assert a
      --    classification nobody made. Measured: omitted stored 'STANDARD',
      --    explicit NULL stored NULL.
      null,
      'ACTIVE');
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
end $$;

-- ============================================================================
-- PART 3 -- Restore the function comments to what 20260914100000 left, which is
--           nothing. `comment on ... is null` removes the comment.
-- ============================================================================
comment on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) is null;
comment on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) is null;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_src text; v_tbl text;
  v_ar_before bigint; v_ap_before bigint; v_ar_now bigint; v_ap_now bigint;
  v_null_before text; v_null_now text;
begin
  -- 4a. Neither line insert names an audit column any more -- the rollback did
  --     what it says, rather than reporting success over an unchanged function.
  foreach v_tbl in array array['ar', 'ap'] loop
    select p.prosrc into v_src
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_create_' || v_tbl || '_invoice';

    if v_src ~ ('insert into mfin\.' || v_tbl || '_invoice_line[^;]*created_by') then
      raise exception 'FAIL: the % line insert still stamps created_by after rollback.', v_tbl;
    end if;
    -- The HEADER stamping belongs to 20260914100000 and must survive.
    if v_src !~ ('insert into mfin\.' || v_tbl || '_invoice[^_][^;]*created_by') then
      raise exception
        'FAIL: the % HEADER insert lost its audit stamping. That belongs to the invoice write '
        'contract, not to this rollback.', v_tbl;
    end if;
  end loop;

  -- 4b. ⚠️ NOT ONE ROW CHANGED. Lines stamped while the fix was live keep their
  --     actor; blanking them would destroy a true audit trail.
  select ar_lines_stamped, ap_lines_stamped, nullability_before
    into v_ar_before, v_ap_before, v_null_before
  from pg_temp.tmp_invoice_audit_rb_before;

  select count(*) into v_ar_now from mfin.ar_invoice_line where created_by is not null;
  select count(*) into v_ap_now from mfin.ap_invoice_line where created_by is not null;

  if v_ar_now <> v_ar_before or v_ap_now <> v_ap_before then
    raise exception
      'FAIL: the stamped-row counts changed during rollback (ar % -> %, ap % -> %). This file writes '
      'no row.', v_ar_before, v_ar_now, v_ap_before, v_ap_now;
  end if;

  -- 4c. And no table changed, for the same reason the migration changed none.
  select coalesce(string_agg(ic.table_name||'.'||ic.column_name||':'||ic.is_nullable, ',' order by ic.table_name, ic.column_name), '<none>')
    into v_null_now
  from information_schema.columns ic
  where ic.table_schema = 'mfin'
    and ic.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');

  if v_null_now is distinct from v_null_before then
    raise exception E'FAIL: the column/nullability map changed during rollback.\nbefore: %\nafter:  %',
      v_null_before, v_null_now;
  end if;

  raise notice
    'Rolled back: both line inserts are back to omitting the audit columns, % AR and % AP stamped '
    'line(s) were left exactly as they were, and no table changed.', v_ar_now, v_ap_now;
end $$;

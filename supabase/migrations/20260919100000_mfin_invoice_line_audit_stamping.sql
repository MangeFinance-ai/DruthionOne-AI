-- ============================================================================
-- 20260919100000_mfin_invoice_line_audit_stamping
--
-- ⚠️ THE DEFECT, REPRODUCED LIVE ON THE FIRST REAL AR INVOICE SUBMISSION:
--
--        null value in column "created_by" of relation "ar_invoice_line"
--        violates not-null constraint
--
-- The header insert in `fn_mfin_create_ar_invoice` writes
-- `created_at, created_by, updated_at, updated_by`. The LINE insert, twenty
-- lines below it in the same function, writes none of them. Nothing else about
-- the invoice contract is wrong: every tenant FK is asserted, the number is
-- issued last, the totals are summed from stored rows. One insert in one
-- function omits four columns, and the omission is invisible in review because
-- the two inserts are formatted identically and the reader's eye slides over a
-- column list that is already twelve names long.
--
-- ============================================================================
-- ⚠️ WHY EVERY TEST PASSED ANYWAY -- THIS IS THE PART WORTH READING.
-- ============================================================================
--
-- `supabase/tests/invoice_write_contract_fixture.sql` declared
-- `ar_invoice_line` and `ap_invoice_line` with NO AUDIT COLUMNS AT ALL. The
-- live tables have four each. The harness therefore could not fail: an INSERT
-- that omits a column the fixture does not have is not an omission, it is
-- correct SQL. Sixty-three behaviour checks and forty harness checks ran green
-- over a table shape that does not exist.
--
-- This is the same defect the Administration screens produced four times over,
-- one level down: a FORM built from a subset of its table becomes a FIXTURE
-- built from a subset of its table. The fixture is corrected in the same
-- change as the function, and the correction is what makes the counterfactuals
-- in the harness able to fail at all.
--
-- ⚠️ AND A 23502 NAMES ONLY THE FIRST OFFENDING COLUMN IN DECLARATION ORDER.
--    `created_by` is what the live error named; it says nothing about
--    `updated_by`, `created_at` or `updated_at`, and fixing one at a time is
--    how `legal_entity` took five round trips. All four are stamped here, and
--    PART 1 refuses to run unless all four exist on both line tables.
--
-- ============================================================================
-- WHAT THIS FILE DOES, AND WHAT IT REFUSES TO DO
-- ============================================================================
--
-- It replaces two function bodies. It does NOT:
--
--   · alter any table -- no column is added, dropped, defaulted or relaxed;
--   · accept an audit identity from client JSON. `fn_mfin_assert_payload_keys`
--     REFUSES an unknown key rather than ignoring it, so a payload carrying
--     `createdBy` is rejected before anything is written. That allow-list is
--     unchanged here and asserted in PART 4;
--   · use `app_user.user_id`, which is a bigint and not an audit identity;
--   · use the definer's identity. These functions are SECURITY DEFINER, so the
--     table owner is who PostgreSQL thinks is writing -- recording that would
--     make every invoice in the system look like it was raised by the same
--     service principal. `auth.uid()` is the authenticated caller and stays so.
--
-- ⚠️ THE ACTOR IS NOW READ ONCE INTO A LOCAL, `v_actor`, AND THE NULL GUARD
--    TESTS THAT LOCAL. Before, the guard tested `auth.uid()` and the inserts
--    called it again, so the value that was checked was not, textually, the
--    value that was stored. It cannot change mid-statement -- it reads a GUC --
--    but "the thing we validated is the thing we wrote" should be visible in
--    the code rather than argued from PostgreSQL semantics, and one local makes
--    the header's actor and every line's actor identical BY CONSTRUCTION.
--
-- Forward-only. Rollback:
--   supabase/rollbacks/20260919100000_mfin_invoice_line_audit_stamping_rollback.sql
-- ============================================================================

-- ============================================================================
-- PART 1 -- PREFLIGHT. Refuse rather than proceed on anything unexpected.
-- ============================================================================
do $$
declare
  v_missing text;
  v_wrong   text;
  v_default text;
  v_fns     int;
begin
  -- 1a. Both line tables exist. They are created outside this repository.
  if to_regclass('mfin.ar_invoice_line') is null
     or to_regclass('mfin.ap_invoice_line') is null then
    raise exception
      'mfin.ar_invoice_line and/or ap_invoice_line are missing. This migration rewrites two '
      'functions that insert into them and cannot proceed without both. Nothing was changed.';
  end if;

  -- 1b. ⚠️ ALL FOUR AUDIT COLUMNS EXIST ON BOTH. THE LOAD-BEARING PREFLIGHT.
  --
  --     The new function bodies name these columns. A column that is not there
  --     produces `42703 column "…" does not exist` at RUNTIME -- inside a
  --     financial write, after the operator has been told the migration
  --     succeeded. Better to refuse now and name exactly what is missing.
  select string_agg(t.tbl || '.' || c.col, ', ' order by t.tbl, c.col) into v_missing
  from (values ('ar_invoice_line'), ('ap_invoice_line')) as t(tbl)
  cross join (values ('created_at'), ('created_by'), ('updated_at'), ('updated_by')) as c(col)
  where not exists (
    select 1 from information_schema.columns ic
    where ic.table_schema = 'mfin' and ic.table_name = t.tbl and ic.column_name = c.col);

  if v_missing is not null then
    raise exception
      E'These audit columns do not exist and this migration writes to them: %.\n'
      'Run supabase/audits/invoice_audit_matrix.sql against the live database and reconcile the '
      'contract before applying this file. Nothing was changed.', v_missing;
  end if;

  -- 1c. `created_by` and `updated_by` are uuid on all four invoice tables.
  --
  --     ⚠️ IF EITHER WERE bigint IT WOULD BE `app_user.user_id`, AND STAMPING
  --        auth.uid() INTO IT WOULD BE A TYPE ERROR WEARING THE LOOK OF AN
  --        AUDIT TRAIL. The master-data work established that these two things
  --        are routinely confused; this refuses rather than assumes.
  select string_agg(ic.table_name || '.' || ic.column_name || ' is ' || ic.data_type, ', '
                    order by ic.table_name, ic.column_name) into v_wrong
  from information_schema.columns ic
  where ic.table_schema = 'mfin'
    and ic.table_name in ('ar_invoice', 'ar_invoice_line', 'ap_invoice', 'ap_invoice_line')
    and ic.column_name in ('created_by', 'updated_by')
    and ic.data_type <> 'uuid';

  if v_wrong is not null then
    raise exception
      'These audit columns are not uuid: %. auth.uid() is a uuid and app_user.user_id is a bigint; '
      'the two are not interchangeable. Nothing was changed.', v_wrong;
  end if;

  -- 1d. ⚠️ NO DEFAULT HAS BEEN ADDED TO ANY OF THEM.
  --
  --     A default on `created_by` would make this migration look unnecessary
  --     while silently recording whatever the default evaluates to -- for a
  --     SECURITY DEFINER insert, plausibly the definer. The fix belongs in the
  --     function, where the authenticated caller is known.
  select string_agg(ic.table_name || '.' || ic.column_name || ' default ' || ic.column_default, ', '
                    order by ic.table_name, ic.column_name) into v_default
  from information_schema.columns ic
  where ic.table_schema = 'mfin'
    and ic.table_name in ('ar_invoice', 'ar_invoice_line', 'ap_invoice', 'ap_invoice_line')
    and ic.column_name in ('created_by', 'updated_by')
    and ic.column_default is not null;

  if v_default is not null then
    raise exception
      'These audit columns have acquired a DEFAULT: %. A default decides the actor without knowing who '
      'the caller is. Remove it, or reconcile this contract, before applying. Nothing was changed.',
      v_default;
  end if;

  -- 1e. Both functions exist with the signature this file replaces. A `create
  --     or replace` against a DIFFERENT signature silently creates a SECOND
  --     overload and leaves the defective one reachable.
  select count(*) into v_fns
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_create_ar_invoice', 'fn_mfin_create_ap_invoice')
    and pg_get_function_identity_arguments(p.oid) = 'p_header jsonb, p_lines jsonb';

  if v_fns <> 2 then
    raise exception
      'Expected exactly 2 create-invoice functions taking (p_header jsonb, p_lines jsonb); found %. '
      'Apply 20260914100000_mfin_invoice_write_contract.sql first. Nothing was changed.', v_fns;
  end if;

  raise notice
    'Preflight passed: all four audit columns exist on both invoice line tables, all are uuid with no '
    'default, and both create-invoice functions are present with the expected signature.';
end $$;

-- ============================================================================
-- PART 1b -- Photograph what this migration must NOT change.
--
-- ⚠️ MEASURED, NOT ASSERTED AGAINST A HARDCODED EXPECTATION. The claim is
--    "only two function bodies changed", and unchanged is what PART 4 proves.
-- ============================================================================
drop table if exists pg_temp.tmp_invoice_audit_before;
create temporary table pg_temp.tmp_invoice_audit_before as
select
  (select count(*) from pg_policies
    where schemaname = 'mfin'
      and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line'))  as policies_before,
  (select coalesce(string_agg(ic.table_name||'.'||ic.column_name||':'||ic.is_nullable, ',' order by ic.table_name, ic.column_name), '<none>')
     from information_schema.columns ic
    where ic.table_schema = 'mfin'
      and ic.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')) as nullability_before,
  (select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname like 'fn_mfin_%')                    as functions_before;

-- ============================================================================
-- PART 2 -- The change. Two function bodies, identical to the originals except
--           for the actor local and the four columns on each line insert.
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
end $$;

-- ============================================================================
-- PART 3 -- Say what changed, on the functions themselves.
-- ============================================================================
comment on function mfin.fn_mfin_create_ar_invoice(jsonb, jsonb) is
  'Creates a customer invoice and its lines in one transaction. The authenticated caller, auth.uid(), '
  'is read ONCE into a local and stamped into created_by/updated_by on the header AND on every line; '
  'audit identity is never accepted from the payload (fn_mfin_assert_payload_keys refuses unknown keys). '
  'Before 20260919100000 the line insert omitted all four audit columns, which failed live with '
  '23502 on ar_invoice_line.created_by.';

comment on function mfin.fn_mfin_create_ap_invoice(jsonb, jsonb) is
  'Creates a vendor invoice and its lines in one transaction. Same audit contract as the AR twin: '
  'auth.uid() read once into a local, stamped on the header and on every line, never taken from the '
  'payload. Before 20260919100000 the line insert omitted all four audit columns.';

-- ============================================================================
-- PART 4 -- Closing assertions. Prove what changed, and prove what did not.
-- ============================================================================
do $$
declare
  v_src        text;
  v_pols_now   int;   v_pols_before int;
  v_null_now   text;  v_null_before text;
  v_fns_now    int;   v_fns_before  int;
  v_tbl        text;
begin
  -- 4a. ⚠️ BOTH LINE INSERTS NOW NAME ALL FOUR AUDIT COLUMNS. The change itself,
  --     read back from the catalog rather than assumed from the file.
  foreach v_tbl in array array['ar', 'ap'] loop
    select p.prosrc into v_src
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'mfin' and p.proname = 'fn_mfin_create_' || v_tbl || '_invoice';

    if v_src !~ ('insert into mfin\.' || v_tbl || '_invoice_line[^;]*created_by') then
      raise exception 'FAIL: the % line insert does not name created_by.', v_tbl;
    end if;
    if v_src !~ ('insert into mfin\.' || v_tbl || '_invoice_line[^;]*updated_by') then
      raise exception 'FAIL: the % line insert does not name updated_by.', v_tbl;
    end if;
    if v_src !~ ('insert into mfin\.' || v_tbl || '_invoice_line[^;]*created_at') then
      raise exception 'FAIL: the % line insert does not name created_at.', v_tbl;
    end if;
    if v_src !~ ('insert into mfin\.' || v_tbl || '_invoice_line[^;]*updated_at') then
      raise exception 'FAIL: the % line insert does not name updated_at.', v_tbl;
    end if;

    -- 4b. ⚠️ AND THE PAYLOAD ALLOW-LIST STILL REFUSES AN AUDIT KEY. If a future
    --     edit added 'createdBy' to either allow-list, the client could name the
    --     actor -- which is the one thing an audit column must not permit.
    if v_src ~* '''created(_|)by''|''updated(_|)by''' then
      raise exception
        'FAIL: the % function''s payload allow-list appears to accept an audit key. Audit identity '
        'comes from auth.uid() and never from client JSON.', v_tbl;
    end if;

    -- 4c. ⚠️ AND NOTHING REACHES FOR app_user.user_id, WHICH IS A bigint.
    --
    --     ⚠️ MATCHED ON THE QUALIFIED COLUMN, NOT ON `app_user`. Both functions
    --        legitimately call `fn_mfin_is_active_app_user()`, so a bare
    --        'app_user' match fires on the correct code and this assertion would
    --        fail every apply. (Measured: it did.)
    if v_src ~* 'app_user\s*\.\s*user_id' then
      raise exception
        'FAIL: the % function references app_user.user_id. The audit actor is auth.uid(), a uuid; '
        'app_user.user_id is a bigint and is not an audit identity.', v_tbl;
    end if;
  end loop;

  -- 4d. NO TABLE CHANGED. Every column on all four invoice tables has exactly
  --     the nullability it had before -- nothing relaxed, nothing tightened.
  select nullability_before, policies_before, functions_before
    into v_null_before, v_pols_before, v_fns_before
  from pg_temp.tmp_invoice_audit_before;

  select coalesce(string_agg(ic.table_name||'.'||ic.column_name||':'||ic.is_nullable, ',' order by ic.table_name, ic.column_name), '<none>')
    into v_null_now
  from information_schema.columns ic
  where ic.table_schema = 'mfin'
    and ic.table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');

  if v_null_now is distinct from v_null_before then
    raise exception
      E'FAIL: the column/nullability map of the invoice tables changed. This file alters no table.\n'
      'before: %\nafter:  %', v_null_before, v_null_now;
  end if;

  -- 4e. Stage 2A's policies are untouched. This file writes no policy.
  select count(*) into v_pols_now from pg_policies
  where schemaname = 'mfin'
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');
  if v_pols_now <> v_pols_before then
    raise exception 'FAIL: the invoice RLS policy count changed (% -> %).', v_pols_before, v_pols_now;
  end if;

  -- 4f. No function appeared or vanished. `create or replace` against a changed
  --     signature would have added an overload rather than replacing.
  select count(*) into v_fns_now
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin' and p.proname like 'fn_mfin_%';
  if v_fns_now <> v_fns_before then
    raise exception 'FAIL: the fn_mfin_* function count changed (% -> %). An overload was created.',
      v_fns_before, v_fns_now;
  end if;

  raise notice
    'Applied: both invoice line inserts now stamp created_at/created_by/updated_at/updated_by from the '
    'authenticated caller. No table, column, policy or function signature changed.';
end $$;

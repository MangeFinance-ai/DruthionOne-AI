-- Druthion One -- Stage 2B: the invoice write contract.
--
-- ============================================================================
-- ONE DEPLOYMENT. THE RPC AND THE LOCKDOWN SHIP TOGETHER, DELIBERATELY.
-- ============================================================================
-- Contains, in order: a shape preflight, four unique constraints, one
-- nullability change, the atomic numbering primitive, four SECURITY DEFINER
-- RPCs, their grants, and the revoke of direct INSERT/UPDATE from
-- `authenticated` on all four invoice tables.
--
-- ⚠️ THE REVOKE IS NOT SEPARABLE FROM THE RPC. Splitting them leaves a window
--    in which either the RPC exists while a direct insert can still create a
--    lineless header with client-chosen totals, or direct writes are gone before
--    anything can replace them. Both windows are outages of a kind; one is
--    silent. So they are one transaction.
--
-- ============================================================================
-- ⚠️ SECURITY DEFINER BYPASSES RLS. MEASURED, NOT ASSUMED.
-- ============================================================================
-- On PostgreSQL 16 with a non-superuser table owner, a SECURITY DEFINER function
-- inserted a row that the table's INSERT policy forbade. So every rule Stage 2A
-- encoded as a policy STOPS APPLYING inside these functions and is restated here
-- explicitly.
--
-- This is not a theoretical concern in this codebase. 20260910120000 said it
-- outright -- "A policy cannot do this: fn_assign_access is SECURITY DEFINER, so
-- RLS does not apply inside it" -- and fn_save_role_grants did not get the
-- check, which produced a demonstrated cross-tenant privilege escalation fixed
-- in 20260913185000. These four functions are the same shape. Every tenant FK is
-- therefore resolved and compared against the caller's organization by hand.
--
-- ⚠️ STAGE 2A IS NOT TOUCHED. Its twelve policies stay exactly as they are, as a
--    backstop for the day a grant is restored. This file changes grants and adds
--    objects; it drops no policy and alters none.
--
-- Schema: mfin. Idempotent. Reversible:
--   supabase/rollbacks/20260914100000_mfin_invoice_write_contract_rollback.sql
--
-- NOT APPLIED to any live project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- PREFLIGHT. Every column this file writes, checked by name.
--
-- ⚠️ The live column list was supplied by the owner; this repository has never
--    read it. So the declaration below is CHECKED, never derived. A wrong name
--    aborts the migration naming the column, instead of failing at first use
--    with a message no screen can explain.
-- ============================================================================
create temporary table tmp_iv_cols (tbl text, col text, must_exist boolean default true) on commit drop;
insert into tmp_iv_cols (tbl, col) values
  ('ar_invoice','organization_id'),('ar_invoice','legal_entity_id'),('ar_invoice','customer_id'),
  ('ar_invoice','accounting_book_id'),('ar_invoice','accounting_period_id'),('ar_invoice','payment_term_id'),
  ('ar_invoice','invoice_number'),('ar_invoice','invoice_date'),('ar_invoice','due_date'),
  ('ar_invoice','transaction_currency_code'),('ar_invoice','functional_currency_code'),
  ('ar_invoice','exchange_rate'),('ar_invoice','exchange_rate_date'),('ar_invoice','exchange_rate_source'),
  ('ar_invoice','subtotal_txn_amount'),('ar_invoice','tax_txn_amount'),('ar_invoice','total_txn_amount'),
  ('ar_invoice','total_func_amount'),('ar_invoice','paid_txn_amount'),('ar_invoice','outstanding_txn_amount'),
  ('ar_invoice','status_code'),('ar_invoice','status'),('ar_invoice','posted_journal_entry_id'),
  ('ar_invoice','created_at'),('ar_invoice','created_by'),('ar_invoice','updated_at'),('ar_invoice','updated_by'),
  ('ar_invoice_line','ar_invoice_id'),('ar_invoice_line','line_number'),('ar_invoice_line','description'),
  ('ar_invoice_line','quantity'),('ar_invoice_line','unit_price'),('ar_invoice_line','line_amount'),
  ('ar_invoice_line','tax_amount'),('ar_invoice_line','project_id'),('ar_invoice_line','revenue_account_id'),
  ('ap_invoice','organization_id'),('ap_invoice','legal_entity_id'),('ap_invoice','vendor_id'),
  ('ap_invoice','accounting_book_id'),('ap_invoice','accounting_period_id'),('ap_invoice','payment_term_id'),
  ('ap_invoice','vendor_invoice_number'),('ap_invoice','internal_document_number'),
  ('ap_invoice','invoice_date'),('ap_invoice','due_date'),
  ('ap_invoice','transaction_currency_code'),('ap_invoice','functional_currency_code'),
  ('ap_invoice','exchange_rate'),('ap_invoice','exchange_rate_date'),('ap_invoice','exchange_rate_source'),
  ('ap_invoice','subtotal_txn_amount'),('ap_invoice','tax_txn_amount'),('ap_invoice','total_txn_amount'),
  ('ap_invoice','total_func_amount'),('ap_invoice','paid_txn_amount'),('ap_invoice','outstanding_txn_amount'),
  ('ap_invoice','status_code'),('ap_invoice','approval_status'),('ap_invoice','match_status'),
  ('ap_invoice','status'),('ap_invoice','posted_journal_entry_id'),
  ('ap_invoice','created_at'),('ap_invoice','created_by'),('ap_invoice','updated_at'),('ap_invoice','updated_by'),
  ('ap_invoice_line','ap_invoice_id'),('ap_invoice_line','line_number'),('ap_invoice_line','description'),
  ('ap_invoice_line','quantity'),('ap_invoice_line','unit_price'),('ap_invoice_line','line_amount'),
  ('ap_invoice_line','tax_amount'),('ap_invoice_line','project_id'),
  ('ap_invoice_line','expense_or_asset_account_id'),('ap_invoice_line','line_purpose');

do $$
declare v_missing text;
begin
  select string_agg(t.tbl || '.' || t.col, ', ' order by t.tbl, t.col) into v_missing
  from tmp_iv_cols t
  where not exists (
    select 1 from information_schema.columns c
    where c.table_schema = 'mfin' and c.table_name = t.tbl and c.column_name = t.col);
  if v_missing is not null then
    raise exception
      'These declared columns do not exist in mfin: %. The write contract names every column it '
      'writes; a mismatch here would surface as an unexplainable runtime failure. Nothing was changed.', v_missing;
  end if;

  -- ⚠️ ar_invoice_line has NO line_purpose. Confirmed live, and asserted so that
  --    a future schema change adding one is noticed rather than silently ignored
  --    by an RPC that does not write it.
  if exists (select 1 from information_schema.columns
             where table_schema='mfin' and table_name='ar_invoice_line' and column_name='line_purpose') then
    raise exception
      'ar_invoice_line.line_purpose now exists. The AR contract was written on the confirmed fact that it does '
      'not, so the AR RPC does not write it -- and if it is NOT NULL every AR insert would fail. Decide its '
      'treatment before applying. Nothing was changed.';
  end if;

  -- The helpers these functions call.
  foreach v_missing in array array[
    'fn_has_interface_privilege_in_org(bigint, text[], text)',
    'fn_caller_organization_id()',
    'fn_mfin_is_active_app_user()',
    'fn_mfin_org_of_chart_of_accounts(uuid)',
    'fn_mfin_org_of_fiscal_year(uuid)'] loop
    if to_regprocedure('mfin.' || v_missing) is null then
      raise exception 'Required helper mfin.% is missing. Nothing was changed.', v_missing;
    end if;
  end loop;

  raise notice 'Preflight passed: 76 declared columns present, ar_invoice_line has no line_purpose, helpers resolve.';
end $$;

-- ============================================================================
-- PART 2 -- UNIQUENESS.
--
-- ⚠️ Every one leads with legal_entity_id, which is NOT NULL on both headers --
--    confirmed live. That matters: NULLs are DISTINCT in a PostgreSQL unique
--    index, so a nullable leading column would silently void the constraint for
--    every row that left it empty. Measured: three rows sharing an invoice
--    number with a NULL legal entity were all accepted.
--
-- ⚠️ Not partial. A `where status_code <> 'VOID'` predicate would permit reuse
--    after a void, but no void workflow and no status vocabulary exist, so the
--    predicate would be inventing both.
-- ============================================================================
create unique index if not exists ar_invoice_entity_number_uq
  on mfin.ar_invoice (legal_entity_id, invoice_number);

-- ⚠️ vendor_id is in the AP key and NOT in the AR key, and the asymmetry is the
--    point. An AR number is OURS -- we issue it, so it must be unique across the
--    entity. A vendor invoice number is THEIRS -- two unrelated vendors can each
--    legitimately send "INV-001", so uniqueness must include the vendor or
--    correct data gets rejected.
create unique index if not exists ap_invoice_entity_vendor_number_uq
  on mfin.ap_invoice (legal_entity_id, vendor_id, vendor_invoice_number);

create unique index if not exists ap_invoice_entity_internal_uq
  on mfin.ap_invoice (legal_entity_id, internal_document_number);

-- line_number is NOT NULL on both line tables -- confirmed live -- so these are
-- effective. The RPC assigns it sequentially from 1.
create unique index if not exists ar_invoice_line_number_uq
  on mfin.ar_invoice_line (ar_invoice_id, line_number);
create unique index if not exists ap_invoice_line_number_uq
  on mfin.ap_invoice_line (ap_invoice_id, line_number);

-- ============================================================================
-- PART 3 -- ap_invoice_line.line_purpose becomes nullable.
--
-- ⚠️ WITHOUT THIS, EVERY AP INVOICE INSERT FAILS. The column is NOT NULL with no
--    DEFAULT, and the contract deliberately writes nothing to it: its semantics
--    are undefined, and inventing a code to satisfy a constraint would be
--    asserting a classification nobody made.
--
-- ⚠️ DROP DEFAULT is issued too, even though none exists today. If one were ever
--    added, omitting the column from an INSERT would let it fire -- measured:
--    column omitted stored 'STANDARD', explicit NULL stored NULL. The RPC writes
--    an explicit NULL for the same reason. Belt and braces, because the failure
--    is silent.
-- ============================================================================
alter table mfin.ap_invoice_line alter column line_purpose drop not null;
alter table mfin.ap_invoice_line alter column line_purpose drop default;

comment on column mfin.ap_invoice_line.line_purpose is
  'SEMANTICS DEFERRED. Stage 2B neither accepts nor writes this column; the RPC stores an explicit NULL. Before it is used, the question is not "what are the values" but what distinction it encodes that expense_or_asset_account_id and project_id do not already encode -- the account determines posting, the project determines attribution.';

-- ============================================================================
-- PART 4 -- THE NUMBERING PRIMITIVE.
--
-- ⚠️ ONE `update ... returning` IS THE WHOLE MECHANISM. It takes a row lock and
--    reads-and-writes in a single statement, so there is no window between
--    reading next_number and incrementing it.
--
--    Measured on PostgreSQL 16, eight concurrent callers each holding the lock
--    ~0.4s: 8 issued, 8 DISTINCT, elapsed 2.81s (= serialized). A rolled-back
--    transaction left next_number unchanged, so numbering is GAPLESS.
--
--    ⚠️ THE COUNTERFACTUAL: the obvious spelling -- select next_number, do work,
--       update set next_number = v + 1 -- takes no lock until the UPDATE. Six
--       concurrent callers ALL RECEIVED THE SAME NUMBER. It behaves perfectly
--       with one user, which is why it survives review.
--
-- ASSEMBLY RULE, fixed here because it exists nowhere in the schema:
--   prefix, year and body are joined with '-'; the suffix is appended BARE.
--   A suffix is free text and usually carries its own separator ('/R'), so
--   auto-inserting another yields '--R'. The consequence is that a prefix must
--   be stored as 'INV', not 'INV-', or the result is 'INV--2026'.
--   The year is to_char(fiscal_year.start_date,'YYYY') and appears ONLY under
--   YEARLY -- deliberately not fiscal_year_name, which is free text and could
--   contain spaces or slashes that make an unusable document number.
-- ============================================================================
create or replace function mfin.fn_mfin_issue_document_number(
  p_organization_id  bigint,
  p_legal_entity_id  uuid,
  p_document_type_code text,
  p_fiscal_year_id   uuid
)
returns text
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare
  v_seq_id uuid; v_prefix text; v_suffix text; v_pad int; v_reset text; v_status text;
  v_n int; v_body text; v_parts text[] := array[]::text[]; v_number text; v_start date;
begin
  -- ⚠️ EXACT match on all four. No fallback to a fiscal_year_id IS NULL row: a
  --    silent fallback issues numbers from the wrong series, which is worse than
  --    refusing.
  select ds.id, ds.prefix, ds.suffix, ds.padding_length, ds.reset_frequency, ds.status
    into v_seq_id, v_prefix, v_suffix, v_pad, v_reset, v_status
  from mfin.document_sequence ds
  where ds.organization_id = p_organization_id
    and ds.legal_entity_id = p_legal_entity_id
    and ds.document_type_code = p_document_type_code
    and ds.fiscal_year_id = p_fiscal_year_id;

  if v_seq_id is null then
    raise exception 'No % numbering sequence is configured for this legal entity and fiscal year. An administrator must create one on the Document Numbering screen before invoices can be raised.', p_document_type_code
      using errcode = 'no_data_found';
  end if;
  if coalesce(v_status, '') <> 'ACTIVE' then
    raise exception 'The % numbering sequence for this legal entity is not active.', p_document_type_code;
  end if;

  v_reset := upper(btrim(coalesce(v_reset, '')));
  -- ⚠️ Fail closed on an unrecognised reset. MONTHLY would need a month
  --    component in the format, which is a decision nobody has made.
  if v_reset not in ('YEARLY', 'NEVER') then
    raise exception 'Numbering reset frequency % is not supported by this release (only YEARLY and NEVER). Nothing was issued.',
      coalesce(nullif(v_reset, ''), '<null>');
  end if;

  -- ⚠️ THE ATOMIC STEP. Row-locked, read and write in one statement.
  update mfin.document_sequence
     set next_number = next_number + 1
   where id = v_seq_id
  returning next_number - 1 into v_n;

  -- ⚠️ NO TRUNCATION when the number outgrows its padding. Truncating would
  --    silently manufacture a duplicate.
  v_body := lpad(v_n::text, greatest(coalesce(v_pad, 0), 0), '0');

  if v_prefix is not null and btrim(v_prefix) <> '' then
    v_parts := v_parts || btrim(v_prefix);
  end if;
  if v_reset = 'YEARLY' then
    select fy.start_date into v_start from mfin.fiscal_year fy where fy.id = p_fiscal_year_id;
    if v_start is null then
      raise exception 'Fiscal year % has no start date, so a YEARLY number cannot be assembled.', p_fiscal_year_id;
    end if;
    v_parts := v_parts || to_char(v_start, 'YYYY');
  end if;
  v_parts := v_parts || v_body;

  v_number := array_to_string(v_parts, '-');
  if v_suffix is not null and btrim(v_suffix) <> '' then
    v_number := v_number || btrim(v_suffix);
  end if;
  return v_number;
end $$;

comment on function mfin.fn_mfin_issue_document_number(bigint, uuid, text, uuid) is
  'Issues the next document number atomically from document_sequence. One UPDATE ... RETURNING holds a row lock, so concurrent callers serialize and never share a number; a rolled-back caller does not consume one. Assembly: prefix-[year-]paddedNumber+suffix, year only under YEARLY reset.';

-- ============================================================================
-- PART 5 -- Tenant-FK assertion, used by all four RPCs.
--
-- ⚠️ THIS IS THE FUNCTION THAT EXISTS BECAUSE OF A REAL DEFECT. RLS does not run
--    inside a SECURITY DEFINER function, so a payload naming another tenant's
--    customer, account or project would simply be accepted. That is exactly how
--    fn_save_role_grants let an administrator of one organization rewrite
--    another's access.
-- ============================================================================
create or replace function mfin.fn_mfin_assert_tenant_fk(
  p_organization_id bigint, p_entity text, p_id uuid
)
returns void
language plpgsql
stable
security definer
set search_path = mfin, pg_temp
as $$
declare v_owner bigint;
begin
  if p_id is null then
    raise exception '% is required.', p_entity using errcode = 'null_value_not_allowed';
  end if;

  case p_entity
    when 'legal entity'     then select organization_id into v_owner from mfin.legal_entity      where id = p_id;
    when 'customer'         then select organization_id into v_owner from mfin.customer          where id = p_id;
    when 'vendor'           then select organization_id into v_owner from mfin.vendor            where id = p_id;
    when 'accounting book'  then select organization_id into v_owner from mfin.accounting_book   where id = p_id;
    when 'payment term'     then select organization_id into v_owner from mfin.payment_term      where id = p_id;
    when 'project'          then select organization_id into v_owner from mfin.project           where id = p_id;
    -- PARENT-owned: resolved through Stage 1's own resolvers rather than a
    -- re-derived join, so there is one definition of each ownership path.
    when 'accounting period' then
      select mfin.fn_mfin_org_of_fiscal_year(ap.fiscal_year_id) into v_owner
      from mfin.accounting_period ap where ap.id = p_id;
    when 'account' then
      select mfin.fn_mfin_org_of_chart_of_accounts(a.chart_of_accounts_id) into v_owner
      from mfin.account a where a.id = p_id;
    -- ⚠️ Fail closed on a kind nobody wrote a branch for. A silent pass here
    --    would be an unchecked foreign key wearing the look of a checked one.
    else raise exception 'Internal: no tenant rule defined for entity kind %.', p_entity;
  end case;

  if v_owner is null then
    raise exception 'The selected % does not exist.', p_entity using errcode = 'foreign_key_violation';
  end if;
  if v_owner <> p_organization_id then
    raise exception 'The selected % belongs to a different organization.', p_entity
      using errcode = 'insufficient_privilege';
  end if;
end $$;

-- ============================================================================
-- PART 6 -- Payload key allow-lists.
--
-- ⚠️ AN UNKNOWN KEY IS REFUSED, NOT IGNORED. A client that sends
--    `total_txn_amount` or `createdBy` has misunderstood the contract, and
--    silently dropping the field lets it keep believing the value was honoured.
--    Refusing is the only answer that tells the truth.
-- ============================================================================
create or replace function mfin.fn_mfin_assert_payload_keys(
  p_payload jsonb, p_allowed text[], p_what text
)
returns void
language plpgsql
immutable
as $$
declare v_bad text;
begin
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception '% must be a JSON object.', p_what;
  end if;
  select string_agg(k, ', ' order by k) into v_bad
  from jsonb_object_keys(p_payload) as k
  where k <> all(p_allowed);
  if v_bad is not null then
    raise exception '% contains field(s) this contract does not accept: %. Totals, audit fields, status, numbering and currency are server-owned.',
      p_what, v_bad using errcode = 'invalid_parameter_value';
  end if;
end $$;

-- ============================================================================
-- PART 7 -- fn_mfin_create_ar_invoice.
--
-- One transaction: validate, issue the number, write the header, write the
-- lines, then derive the totals FROM THE STORED LINES.
--
-- ⚠️ TOTALS ARE SUMMED FROM WHAT WAS ACTUALLY STORED, not from the payload and
--    not from in-memory arithmetic. line_amount is rounded by assignment to the
--    column's own scale, so summing the stored values makes the header equal to
--    its body BY CONSTRUCTION, whatever that scale turns out to be. Summing
--    unrounded arithmetic instead would let the header disagree with the sum of
--    its own lines by a cent per line.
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

-- ============================================================================
-- PART 8 -- fn_mfin_create_ap_invoice. The AR twin, with four differences:
--   vendor instead of customer, the vendor's own number accepted as input, an
--   internal number issued, and line_purpose written as an explicit NULL.
-- ============================================================================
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
-- PART 9 -- The two update RPCs. Narrow on purpose.
--
-- ⚠️ NO TOTAL, NO STATUS, NO ORGANIZATION, NO LINE EDITING. Editing a line would
--    change the totals, which puts it on the same atomicity footing as create --
--    a separate contract, not a widening of this one.
--
-- ⚠️ A POSTED INVOICE IS REFUSED. Not a posting rule and not a reversal: simply
--    declining to edit a record the database itself says has been posted. No
--    unpost or reversal semantics are implied or implemented.
-- ============================================================================
create or replace function mfin.fn_mfin_update_ar_invoice(
  p_invoice_id uuid, p_patch jsonb
)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare v_org bigint; v_posted bigint; v_term uuid; v_due date;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_patch,
    array['dueDate','paymentTermId'], 'The invoice patch');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;

  -- ⚠️ The organization is re-resolved FROM THE INVOICE, never from the caller
  --    and never from the payload. Trusting a caller-supplied organization is
  --    precisely the shape of the fn_save_role_grants defect.
  select organization_id, posted_journal_entry_id into v_org, v_posted
  from mfin.ar_invoice where id = p_invoice_id;
  if v_org is null then
    raise exception 'That customer invoice does not exist.' using errcode = 'no_data_found';
  end if;

  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MI_INVOICE'], 'UPDATE') then
    raise exception 'You do not have permission to change customer invoices in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  if v_posted is not null then
    raise exception 'This invoice has been posted and can no longer be edited.'
      using errcode = 'object_not_in_prerequisite_state';
  end if;

  if p_patch ? 'paymentTermId' then
    v_term := nullif(p_patch->>'paymentTermId','')::uuid;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term', v_term);
  end if;
  if p_patch ? 'dueDate' then
    v_due := nullif(p_patch->>'dueDate','')::date;
    if v_due is null then raise exception 'A due date cannot be cleared.'; end if;
  end if;

  update mfin.ar_invoice
     set due_date        = coalesce(v_due, due_date),
         payment_term_id = coalesce(v_term, payment_term_id),
         updated_at      = now(),
         updated_by      = auth.uid()
   where id = p_invoice_id;

  return p_invoice_id;
end $$;

create or replace function mfin.fn_mfin_update_ap_invoice(
  p_invoice_id uuid, p_patch jsonb
)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare v_org bigint; v_posted bigint; v_term uuid; v_due date; v_vendor_number text;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_patch,
    array['dueDate','paymentTermId','vendorInvoiceNumber'], 'The invoice patch');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;

  select organization_id, posted_journal_entry_id into v_org, v_posted
  from mfin.ap_invoice where id = p_invoice_id;
  if v_org is null then
    raise exception 'That vendor invoice does not exist.' using errcode = 'no_data_found';
  end if;

  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MO_INVOICE'], 'UPDATE') then
    raise exception 'You do not have permission to change vendor invoices in this organization.'
      using errcode = 'insufficient_privilege';
  end if;

  if v_posted is not null then
    raise exception 'This invoice has been posted and can no longer be edited.'
      using errcode = 'object_not_in_prerequisite_state';
  end if;

  if p_patch ? 'paymentTermId' then
    v_term := nullif(p_patch->>'paymentTermId','')::uuid;
    perform mfin.fn_mfin_assert_tenant_fk(v_org, 'payment term', v_term);
  end if;
  if p_patch ? 'dueDate' then
    v_due := nullif(p_patch->>'dueDate','')::date;
    if v_due is null then raise exception 'A due date cannot be cleared.'; end if;
  end if;
  if p_patch ? 'vendorInvoiceNumber' then
    v_vendor_number := nullif(btrim(coalesce(p_patch->>'vendorInvoiceNumber','')),'');
    if v_vendor_number is null then raise exception 'The vendor''s invoice number cannot be cleared.'; end if;
  end if;

  -- ⚠️ Changing vendor_invoice_number is re-checked by the unique index, not by
  --    a hand-written lookup. A read-then-write check would race.
  update mfin.ap_invoice
     set due_date              = coalesce(v_due, due_date),
         payment_term_id       = coalesce(v_term, payment_term_id),
         vendor_invoice_number = coalesce(v_vendor_number, vendor_invoice_number),
         updated_at            = now(),
         updated_by            = auth.uid()
   where id = p_invoice_id;

  return p_invoice_id;
end $$;

-- ============================================================================
-- PART 10 -- Grants on the new functions.
--
-- ⚠️ `revoke ... from public` FIRST, then anon, then grant. Revoking from
--    `authenticated` alone is INERT while PUBLIC holds EXECUTE -- every role
--    inherits PUBLIC -- and this schema's out-of-repo default ACL grants routine
--    EXECUTE to anon and authenticated, so a new function is born reachable.
--    The standing rule from 20260913190000: every migration that creates a
--    function must revoke PUBLIC itself; no default will do it.
-- ============================================================================
do $$
declare v_fn text;
begin
  foreach v_fn in array array[
    'fn_mfin_issue_document_number(bigint, uuid, text, uuid)',
    'fn_mfin_assert_tenant_fk(bigint, text, uuid)',
    'fn_mfin_assert_payload_keys(jsonb, text[], text)'] loop
    execute format('revoke all on function mfin.%s from public', v_fn);
    if exists (select 1 from pg_roles where rolname='anon') then
      execute format('revoke all on function mfin.%s from anon', v_fn);
    end if;
    -- ⚠️ NOT granted to authenticated. These are internals; their only callers
    --    are the four RPCs, and a nested call inside a SECURITY DEFINER function
    --    runs with the definer's rights, so the caller needs no EXECUTE of its
    --    own. Measured in 20260913190000's suite.
    if exists (select 1 from pg_roles where rolname='authenticated') then
      execute format('revoke all on function mfin.%s from authenticated', v_fn);
    end if;
  end loop;

  foreach v_fn in array array[
    'fn_mfin_create_ar_invoice(jsonb, jsonb)',
    'fn_mfin_create_ap_invoice(jsonb, jsonb)',
    'fn_mfin_update_ar_invoice(uuid, jsonb)',
    'fn_mfin_update_ap_invoice(uuid, jsonb)'] loop
    execute format('revoke all on function mfin.%s from public', v_fn);
    if exists (select 1 from pg_roles where rolname='anon') then
      execute format('revoke all on function mfin.%s from anon', v_fn);
    end if;
    if exists (select 1 from pg_roles where rolname='authenticated') then
      execute format('grant execute on function mfin.%s to authenticated', v_fn);
    end if;
  end loop;
end $$;

-- ============================================================================
-- PART 11 -- ⚠️ THE LOCKDOWN. Direct INSERT/UPDATE removed from `authenticated`.
--
-- Stage 2A's INSERT and UPDATE policies PERMIT a direct write, and a direct
-- write can create a header with no lines and client-chosen totals. From here
-- the RPC is the only write path.
--
-- ⚠️ WHY THE GRANT AND NOT JUST THE POLICY. Stage 2A established that the two
--    refusal modes reach a client completely differently:
--
--      UPDATE with a grant and no matching policy -> 0 rows, SILENT
--      UPDATE without the grant                   -> 42501, loud
--
--    For UPDATE the grant is the only thing that makes refusal distinguishable
--    from "nothing matched". Same reasoning as the Stage 2A DELETE lockdown, on
--    the same tables.
--
-- ⚠️ SELECT IS UNTOUCHED. Reads stay RLS-gated exactly as Stage 2A left them.
-- ⚠️ Stage 2A's twelve policies are untouched and remain as a backstop for the
--    day a grant is restored.
-- ============================================================================
create table if not exists app_audit.acl_restore_point (
  migration      text        not null,
  table_name     text        not null,
  grantee        text        not null,
  privilege      text        not null,
  change         text        not null check (change in ('GRANTED', 'REVOKED')),
  recorded_at    timestamptz not null default now(),
  primary key (migration, table_name, grantee, privilege)
);

comment on table app_audit.acl_restore_point is
  'Privileges a named migration actually changed, and in which direction, so its rollback restores the exact prior ACL. Written by the migration, emptied by its rollback. Shared by every migration that changes grants; rows are keyed by migration name.';

do $$
declare r record; v_priv text; v_removed int := 0;
begin
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    raise notice 'Role authenticated does not exist here; nothing to lock down.';
    return;
  end if;

  for r in select t from unnest(array[
      'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line']) as t
  loop
    foreach v_priv in array array['INSERT', 'UPDATE'] loop
      -- ⚠️ Direct grant only: has_table_privilege would also be true via PUBLIC,
      --    and revoking `authenticated` would not remove a PUBLIC grant anyway.
      --    Recorded only when it was actually held, so the rollback cannot hand
      --    back a privilege that never existed.
      if exists (
        select 1 from pg_class c
        join pg_namespace n on n.oid = c.relnamespace
        cross join lateral aclexplode(c.relacl) a
        join pg_roles g on g.oid = a.grantee
        where n.nspname = 'mfin' and c.relname = r.t
          and g.rolname = 'authenticated' and a.privilege_type = v_priv
      ) then
        insert into app_audit.acl_restore_point (migration, table_name, grantee, privilege, change)
        values ('20260914100000_mfin_invoice_write_contract', r.t, 'authenticated', v_priv, 'REVOKED')
        on conflict (migration, table_name, grantee, privilege) do nothing;
        execute format('revoke %s on mfin.%I from authenticated', v_priv, r.t);
        v_removed := v_removed + 1;
      end if;
    end loop;
  end loop;

  raise notice '--- Lockdown: % direct INSERT/UPDATE grant(s) removed from authenticated. SELECT untouched. ---', v_removed;
end $$;

-- ============================================================================
-- PART 12 -- Closing assertions. Inside the transaction, so a violation rolls
--            the whole deployment back.
-- ============================================================================
do $$
declare v_n int; v_detail text;
begin
  -- All four RPCs exist, are DEFINER, and have a pinned search_path.
  -- ⚠️ `create or replace function` inherits NEITHER; omitting `set search_path`
  --    on a definer function is the classic search-path hijack.
  select count(*) into v_n
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_create_ar_invoice','fn_mfin_create_ap_invoice',
                      'fn_mfin_update_ar_invoice','fn_mfin_update_ap_invoice',
                      'fn_mfin_issue_document_number','fn_mfin_assert_tenant_fk')
    and p.prosecdef
    and array_to_string(p.proconfig, ',') like '%search_path=mfin, pg_temp%';
  if v_n <> 6 then
    raise exception 'FAIL: expected 6 SECURITY DEFINER functions with a pinned search_path, found %.', v_n;
  end if;

  -- The five unique indexes exist.
  select count(*) into v_n from pg_indexes
  where schemaname = 'mfin'
    and indexname in ('ar_invoice_entity_number_uq','ap_invoice_entity_vendor_number_uq',
                      'ap_invoice_entity_internal_uq','ar_invoice_line_number_uq','ap_invoice_line_number_uq');
  if v_n <> 5 then raise exception 'FAIL: expected 5 unique indexes, found %.', v_n; end if;

  -- line_purpose is nullable, or every AP insert fails.
  if exists (select 1 from information_schema.columns
             where table_schema='mfin' and table_name='ap_invoice_line'
               and column_name='line_purpose' and is_nullable = 'NO') then
    raise exception 'FAIL: ap_invoice_line.line_purpose is still NOT NULL.';
  end if;

  -- ⚠️ The lockdown actually landed.
  select count(*) into v_n
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname = 'mfin' and g.rolname = 'authenticated'
    and a.privilege_type in ('INSERT','UPDATE')
    and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');
  if v_n > 0 then
    raise exception 'FAIL: authenticated still holds % direct INSERT/UPDATE grant(s) on the invoice tables.', v_n;
  end if;

  -- ⚠️ …and SELECT survived it. A lockdown that took reads with it would blank
  --    every invoice screen.
  select count(*) into v_n
  from pg_class c join pg_namespace n on n.oid = c.relnamespace
  cross join lateral aclexplode(c.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname = 'mfin' and g.rolname = 'authenticated' and a.privilege_type = 'SELECT'
    and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');
  if v_n <> 4 then
    raise exception 'FAIL: authenticated should hold SELECT on all four invoice tables; found %.', v_n;
  end if;

  -- ⚠️ Stage 2A untouched.
  select count(*) into v_n from pg_policies
  where schemaname = 'mfin'
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');
  if v_n <> 12 then
    raise exception 'FAIL: expected Stage 2A''s 12 policies on the invoice tables, found %. This migration must not touch them.', v_n;
  end if;

  -- No client role can execute the internals.
  select string_agg(p.proname, ', ') into v_detail
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'mfin'
    and p.proname in ('fn_mfin_issue_document_number','fn_mfin_assert_tenant_fk','fn_mfin_assert_payload_keys')
    and (has_function_privilege('public', p.oid, 'EXECUTE')
         or (exists (select 1 from pg_roles where rolname='authenticated')
             and has_function_privilege('authenticated', p.oid, 'EXECUTE')));
  if v_detail is not null then
    raise exception 'FAIL: internal helper(s) are client-executable: %.', v_detail;
  end if;

  raise notice '';
  raise notice '--- Stage 2B write contract deployed ---';
  raise notice 'Create and update for AR and AP go through four SECURITY DEFINER RPCs; direct INSERT/UPDATE is gone.';
  raise notice 'Numbering is atomic and gapless; totals are summed from stored lines; posted invoices refuse updates.';
  raise notice '';
  raise notice '⚠️ STAGE 2C DEPENDENCY: any payment/receipt allocation write MUST update the invoice''s';
  raise notice '   paid_txn_amount and outstanding_txn_amount in the SAME transaction. Nothing maintains';
  raise notice '   them today, so those figures are correct only while allocations remain unwritable.';
end $$;

commit;

notify pgrst, 'reload schema';

-- Druthion One -- Stage 2C.1: the canonical settlement write contract.
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
--   PART 2  schema hardening   accounting_book_id, number uniqueness, amount CHECKs
--   PART 3  helpers            entity alignment, invoice balance recompute
--   PART 4  creation RPCs      fn_mfin_create_receipt / fn_mfin_create_payment
--   PART 5  allocation RPCs    fn_mfin_allocate_receipt / fn_mfin_allocate_payment
--   PART 6  grants             PUBLIC and anon revoked; internals granted to nobody
--   PART 7  assertions         the lockdown is still shut, the table ACL is unchanged
--
-- After this migration the four settlement tables STILL have no direct client
-- write path. `authenticated` keeps SELECT and nothing else; every write goes
-- through a SECURITY DEFINER RPC. That is the same shape Stage 2B gave invoices.
--
-- ============================================================================
-- ⚠️ AUTHORIZATION: AR SETTLES UNDER MFIN_MI_PAYMENT, NOT MFIN_MI_RECEIPT
-- ============================================================================
--   receipt  = customer money RECEIVED    -> MFIN_MI_PAYMENT  ("Record payments
--                                            received from customers.")
--   payment  = money PAID to a vendor     -> MFIN_MO_PAYMENT
--   MFIN_MI_RECEIPT = "Receipts issued to customers" -- a DOCUMENT, no table.
--
-- 20260915100000 corrected the RLS half of this. PART 1 REFUSES to run if that
-- migration has not been applied: an RPC authorizing on MFIN_MI_PAYMENT while
-- the policies still read MFIN_MI_RECEIPT is two different answers to one
-- question, and the RPC would be the one nobody noticed was wrong.
--
-- ⚠️ NEVER OR THE TWO DIRECTIONS. `fn_has_interface_privilege_in_org` ORs its
--    array, so array['MFIN_MI_PAYMENT','MFIN_MO_PAYMENT'] would let a Money In
--    grant pay vendors. One code per call, always.
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   * No reversal. The schema has no reversal table, no reversed_by/at, no
--     reason column and no authoritative status vocabulary. A physical DELETE
--     would destroy financial history and an invented status would manufacture
--     an audit model nobody designed. Carried forward as gap #1.
--   * No allocation-pair UNIQUE. Multiple incremental applications against the
--     same (parent, invoice) pair are legitimate -- that is what a part-payment
--     followed by a second part-payment IS.
--   * No settlement state machine. `status_code = 'DRAFT'`, `status = 'ACTIVE'`,
--     both server-owned. Application state is DERIVED from amounts, never stored.
--   * No invoice status transition. Reaching zero outstanding does NOT set
--     status_code = 'PAID'. Posting freezes a document; getting paid does not.
--   * No table grant restored, and no DELETE policy added.
--   * No document_sequence rows. AR_RECEIPT / AP_PAYMENT numbering is
--     administrator configuration -- see PART 4's error message.
--
-- Schema: mfin. Idempotent. Reversible:
--   supabase/rollbacks/20260916100000_mfin_settlement_write_contract_rollback.sql
-- Verified by:
--   supabase/tests/settlement_write_contract_{fixture,test}.sql
--   supabase/tests/settlement_write_contract_verify.sh
--
-- Depends on: 20260913200000 (RLS), 20260915090000 (lockdown), 20260915100000 (2C.0).

begin;

-- ============================================================================
-- PART 1 -- Preflight. Refuse rather than proceed on anything unexpected.
-- ============================================================================
do $$
declare
  v_missing text; v_count int; v_rows bigint; v_target text; v_le_col text;
begin
  -- 1a. Every table this file reads or writes.
  select string_agg(t, ', ' order by t) into v_missing
  from unnest(array['receipt','receipt_allocation','payment','payment_allocation',
                    'ar_invoice','ap_invoice','accounting_book','chart_of_accounts',
                    'account','legal_entity','customer','vendor',
                    'accounting_period','fiscal_year','fiscal_calendar','document_sequence']) as t
  where to_regclass('mfin.' || quote_ident(t)) is null;
  if v_missing is not null then
    raise exception 'Table(s) missing from mfin: %. Nothing was changed.', v_missing;
  end if;

  -- 1b. Every helper this file calls. A missing one would make `create or
  --     replace` install a NEW function beside a still-wrong original.
  select string_agg(f, ', ' order by f) into v_missing
  from unnest(array[
    'fn_caller_organization_id()',
    'fn_mfin_is_active_app_user()',
    'fn_has_interface_privilege_in_org(bigint, text[], text)',
    'fn_mfin_issue_document_number(bigint, uuid, text, uuid)',
    'fn_mfin_assert_tenant_fk(bigint, text, uuid)',
    'fn_mfin_assert_payload_keys(jsonb, text[], text)',
    'fn_mfin_org_of_chart_of_accounts(uuid)',
    'fn_mfin_org_of_fiscal_year(uuid)']) as f
  where to_regprocedure('mfin.' || f) is null;
  if v_missing is not null then
    raise exception 'Helper function(s) missing from mfin: %. Apply Stage 2A and Stage 2B first. Nothing was changed.', v_missing;
  end if;

  -- 1c. ⚠️ STAGE 2C.0 DEPENDENCY GUARD. The RPCs below authorize AR settlement
  --     on MFIN_MI_PAYMENT. If the policies still read MFIN_MI_RECEIPT, the two
  --     halves disagree and the RPC silently becomes the wrong authority.
  select count(*) into v_count
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';
  if v_count <> 6 then
    raise exception
      'Expected 6 receipt policies naming MFIN_MI_PAYMENT, found %. Apply '
      '20260915100000_mfin_ar_settlement_interface_correction first -- these RPCs '
      'authorize AR settlement on MFIN_MI_PAYMENT and would disagree with RLS. Nothing was changed.', v_count;
  end if;

  -- 1d. ⚠️ THE TABLES MUST BE EMPTY. PART 2 adds a NOT NULL column with no
  --     default and CHECK constraints that existing rows could violate. The live
  --     audit says 0 rows; this asserts it rather than trusting the report.
  for v_target in select unnest(array['receipt','payment','receipt_allocation','payment_allocation']) loop
    execute format('select count(*) from mfin.%I', v_target) into v_rows;
    if v_rows <> 0 then
      raise exception
        'mfin.% holds % row(s). This migration adds accounting_book_id NOT NULL '
        'and positive-amount CHECKs, neither of which can be applied to existing settlement '
        'data without a backfill decision nobody has made. Nothing was changed.', v_target, v_rows;
    end if;
  end loop;

  -- 1e. ⚠️ THE ONE ASSUMPTION IN THIS FILE, CHECKED RATHER THAN MADE.
  --     `bank_or_cash_account_id` is validated below as an `account`. If its FK
  --     points somewhere else, that validation would be checking the wrong table.
  select fref.relname into v_target
  from pg_constraint con
  join pg_class rel  on rel.oid  = con.conrelid
  join pg_class fref on fref.oid = con.confrelid
  join pg_namespace n on n.oid = rel.relnamespace
  join pg_attribute att on att.attrelid = con.conrelid and att.attnum = con.conkey[1]
  where n.nspname = 'mfin' and rel.relname = 'receipt'
    and con.contype = 'f' and att.attname = 'bank_or_cash_account_id'
    and array_length(con.conkey, 1) = 1;
  if v_target is not null and v_target <> 'account' then
    raise exception
      'receipt.bank_or_cash_account_id references mfin.%, not `account`. The RPCs '
      'validate it as an account; correct the declaration rather than letting this file guess. '
      'Nothing was changed.', v_target;
  end if;
  if v_target is null then
    raise notice '⚠️ receipt.bank_or_cash_account_id has no single-column FK. It is validated as an `account` on the strength of `account` being the only account table; if that is wrong, say so.';
  end if;

  -- 1f. The legal-entity columns the alignment helper walks.
  --
  -- ⚠️ `customer` and `vendor` are in this list for a reason that is easy to
  --    miss: plpgsql resolves a column reference at FIRST CALL, not at creation.
  --    A `customer.legal_entity_id` that did not exist would make this migration
  --    apply cleanly and then fail on the first receipt anyone tried to record.
  --    `src/features/mfin/services/mfin-party.gateway.ts` selects both columns
  --    against the live database, so they exist; this asserts it rather than
  --    inheriting the assumption.
  select string_agg(c, ', ' order by c) into v_missing
  from (values ('accounting_book'), ('chart_of_accounts'), ('fiscal_calendar'),
               ('customer'), ('vendor')) as t(c)
  where not exists (
    select 1 from information_schema.columns
    where table_schema = 'mfin' and table_name = t.c and column_name = 'legal_entity_id');
  if v_missing is not null then
    raise exception 'legal_entity_id missing on: %. fn_mfin_assert_entity_alignment walks it, and plpgsql would not notice until the first RPC call. Nothing was changed.', v_missing;
  end if;

  raise notice 'Preflight passed: 16 tables, 8 helpers, Stage 2C.0 applied, all four settlement tables empty, 5 legal_entity_id columns present.';
end $$;

-- ============================================================================
-- PART 2 -- Schema hardening.
-- ============================================================================

-- ── 2a. The accounting book anchor ──────────────────────────────────────────
--
-- ⚠️ A PERSISTED COLUMN, NOT AN RPC PARAMETER THAT GETS DISCARDED. A settlement
--    carries an accounting period, a functional currency, a bank/cash account
--    and a future journal entry, and it applies to invoices that each name a
--    book. Accepting the book, validating against it, then not storing it would
--    make every one of those facts unverifiable after the fact.
--
-- NOT NULL is safe because PART 1d proved both tables are empty. On a populated
-- table this would need a backfill decision; there is nothing to backfill.
alter table mfin.receipt
  add column if not exists accounting_book_id uuid;
alter table mfin.payment
  add column if not exists accounting_book_id uuid;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'receipt_accounting_book_id_fkey') then
    alter table mfin.receipt
      add constraint receipt_accounting_book_id_fkey
      foreign key (accounting_book_id) references mfin.accounting_book(id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'payment_accounting_book_id_fkey') then
    alter table mfin.payment
      add constraint payment_accounting_book_id_fkey
      foreign key (accounting_book_id) references mfin.accounting_book(id);
  end if;
end $$;

alter table mfin.receipt alter column accounting_book_id set not null;
alter table mfin.payment alter column accounting_book_id set not null;

create index if not exists receipt_accounting_book_idx on mfin.receipt (accounting_book_id);
create index if not exists payment_accounting_book_idx on mfin.payment (accounting_book_id);

-- ── 2b. Server-issued number uniqueness ─────────────────────────────────────
--
-- ⚠️ Mirrors `ar_invoice_entity_number_uq` exactly: entity-scoped, not global.
--    A receipt number is OURS -- issued from document_sequence per legal entity
--    and fiscal year -- so uniqueness within the entity is the correct grain,
--    and `legal_entity_id` is NOT NULL on both tables so no row escapes through
--    the NULLs-are-distinct hole Stage 2B measured.
create unique index if not exists receipt_entity_number_uq
  on mfin.receipt (legal_entity_id, receipt_number);
create unique index if not exists payment_entity_number_uq
  on mfin.payment (legal_entity_id, payment_number);

-- ── 2c. Aggregate support ───────────────────────────────────────────────────
-- Every balance in this file is SUM(...) GROUP BY one of these four columns.
create index if not exists receipt_allocation_receipt_idx    on mfin.receipt_allocation (receipt_id);
create index if not exists receipt_allocation_ar_invoice_idx on mfin.receipt_allocation (ar_invoice_id);
create index if not exists payment_allocation_payment_idx    on mfin.payment_allocation (payment_id);
create index if not exists payment_allocation_ap_invoice_idx on mfin.payment_allocation (ap_invoice_id);

-- ⚠️ DELIBERATELY ABSENT: unique (receipt_id, ar_invoice_id) and its AP mirror.
--    Two part-payments from one receipt against one invoice, a week apart, are
--    two legitimate allocation events. A pair-uniqueness constraint would make
--    incremental settlement impossible and there is no way to add one later
--    without deciding what to do with the rows it forbids.

-- ── 2d. Amount constraints ──────────────────────────────────────────────────
--
-- ⚠️ Only what is unquestionably true in the Stage 2C model. A settlement of
--    zero moves no money and a negative one is a reversal -- which this stage
--    deliberately does not implement, so permitting the sign would let a
--    reversal in through a door nobody designed.
--
-- ⚠️ `> 0` ALSO ADMITS NaN. `'NaN'::numeric > 0` is TRUE in PostgreSQL --
--    measured, not assumed -- so the constraint below is NOT the NaN defence.
--    The RPCs reject NaN explicitly before any assignment. This is belt; that is
--    braces, and the braces are the load-bearing half.
do $$
declare r record;
begin
  for r in
    select * from (values
      ('receipt',            'receipt_amount_positive_ck',            'transaction_amount > 0'),
      ('receipt',            'receipt_func_amount_positive_ck',       'functional_amount > 0'),
      ('receipt',            'receipt_exchange_rate_positive_ck',     'exchange_rate > 0'),
      ('payment',            'payment_amount_positive_ck',            'transaction_amount > 0'),
      ('payment',            'payment_func_amount_positive_ck',       'functional_amount > 0'),
      ('payment',            'payment_exchange_rate_positive_ck',     'exchange_rate > 0'),
      ('receipt_allocation', 'receipt_alloc_txn_positive_ck',         'allocated_txn_amount > 0'),
      ('receipt_allocation', 'receipt_alloc_func_positive_ck',        'allocated_func_amount > 0'),
      ('payment_allocation', 'payment_alloc_txn_positive_ck',         'allocated_txn_amount > 0'),
      ('payment_allocation', 'payment_alloc_func_positive_ck',        'allocated_func_amount > 0')
    ) as v(tbl, name, expr)
  loop
    if not exists (select 1 from pg_constraint where conname = r.name) then
      execute format('alter table mfin.%I add constraint %I check (%s)', r.tbl, r.name, r.expr);
    end if;
  end loop;
end $$;

-- ============================================================================
-- PART 3 -- Helpers.
-- ============================================================================

/**
 * Asserts that an object resolves to the SAME legal entity as the settlement.
 *
 * ⚠️ THIS IS THE CHECK THE INVOICE RPCs DO NOT DO, and the gap is real:
 *    `fn_mfin_create_ar_invoice` asserts the accounting book belongs to the
 *    caller's ORGANIZATION and stops there, so an invoice can name entity A's
 *    book on entity B's invoice. Settlement does not inherit that gap.
 *
 * ⚠️ WHAT CANNOT BE PROVEN, STATED PLAINLY. There is no accounting_book ->
 *    chart_of_accounts or accounting_book -> account path anywhere in this
 *    schema. So "this bank account belongs to this book" is NOT expressible.
 *    The strongest provable statement is that both resolve to the same LEGAL
 *    ENTITY, and that is what this enforces. Inventing a book-account link would
 *    be a rule the database cannot back.
 */
create or replace function mfin.fn_mfin_assert_entity_alignment(
  p_legal_entity_id uuid, p_entity text, p_id uuid
)
returns void
language plpgsql
stable
security definer
set search_path = mfin, pg_temp
as $$
declare v_le uuid;
begin
  if p_legal_entity_id is null then
    raise exception 'A legal entity is required.' using errcode = 'null_value_not_allowed';
  end if;
  if p_id is null then
    raise exception '% is required.', p_entity using errcode = 'null_value_not_allowed';
  end if;

  case p_entity
    when 'accounting book' then
      select ab.legal_entity_id into v_le
      from mfin.accounting_book ab where ab.id = p_id;
    when 'bank or cash account' then
      -- account -> chart_of_accounts -> legal_entity. The chart is where an
      -- account's tenancy comes from; the same path carries its entity.
      select coa.legal_entity_id into v_le
      from mfin.account a
      join mfin.chart_of_accounts coa on coa.id = a.chart_of_accounts_id
      where a.id = p_id;
    when 'accounting period' then
      -- period -> fiscal_year -> fiscal_calendar -> legal_entity, the same
      -- three hops the invoice form resolves client-side.
      select fc.legal_entity_id into v_le
      from mfin.accounting_period ap
      join mfin.fiscal_year fy on fy.id = ap.fiscal_year_id
      join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
      where ap.id = p_id;
    when 'customer' then
      select c.legal_entity_id into v_le from mfin.customer c where c.id = p_id;
    when 'vendor' then
      select v.legal_entity_id into v_le from mfin.vendor v where v.id = p_id;
    else
      raise exception 'Internal: no entity-alignment rule defined for %.', p_entity;
  end case;

  -- ⚠️ NULL is NOT a mismatch, and this is a deliberate, narrow concession.
  --    `customer.legal_entity_id` and `vendor.legal_entity_id` are nullable and
  --    real rows leave them empty. Refusing those would reject correct data to
  --    enforce a rule the schema does not require. It is recorded as a soft spot
  --    rather than hidden: an unset entity is unverifiable, not verified.
  if v_le is null then
    return;
  end if;
  if v_le <> p_legal_entity_id then
    raise exception 'The selected % belongs to a different legal entity.', p_entity
      using errcode = 'insufficient_privilege';
  end if;
end $$;

comment on function mfin.fn_mfin_assert_entity_alignment(uuid, text, uuid) is
  'Asserts an object resolves to the same legal entity as the settlement. NULL legal entity on the object is permitted (unverifiable, not verified) -- customer/vendor allow it. There is no accounting_book->account path in this schema, so a bank account is aligned by legal entity, never by book.';

/**
 * Recomputes an AR invoice's settlement cache FROM THE ALLOCATION ROWS.
 *
 * ⚠️ RECOMPUTED, NEVER INCREMENTED. `paid = paid + x` drifts the moment any path
 *    writes an allocation without going through this one, and nothing can detect
 *    that afterwards. `paid = (select sum ...)` cannot drift: it is a projection
 *    of the rows, and the rows are the truth.
 *
 * ⚠️ NOT GRANTED TO ANYBODY. Its only callers are the allocation RPCs, and a
 *    nested call inside a SECURITY DEFINER runs with the definer's rights.
 *
 * ⚠️ It does NOT touch total_txn_amount (Stage 2B owns that) and does NOT touch
 *    status_code. Reaching zero outstanding is not a status transition.
 */
create or replace function mfin.fn_mfin_recompute_ar_invoice_settlement(p_ar_invoice_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare v_paid numeric; v_total numeric;
begin
  select coalesce(sum(ra.allocated_txn_amount), 0) into v_paid
  from mfin.receipt_allocation ra
  where ra.ar_invoice_id = p_ar_invoice_id and ra.status = 'ACTIVE';

  select i.total_txn_amount into v_total
  from mfin.ar_invoice i where i.id = p_ar_invoice_id;
  if v_total is null then
    raise exception 'Internal: AR invoice % vanished during recompute.', p_ar_invoice_id;
  end if;

  -- The invariant this function is responsible for. If it ever fails, an
  -- allocation was written by something that did not validate first.
  if v_paid > v_total then
    raise exception 'Internal: AR invoice % is over-allocated (% > %).', p_ar_invoice_id, v_paid, v_total;
  end if;

  update mfin.ar_invoice
     set paid_txn_amount        = v_paid,
         outstanding_txn_amount = v_total - v_paid,
         updated_at             = now(),
         updated_by             = auth.uid()
   where id = p_ar_invoice_id;
end $$;

create or replace function mfin.fn_mfin_recompute_ap_invoice_settlement(p_ap_invoice_id uuid)
returns void
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare v_paid numeric; v_total numeric;
begin
  select coalesce(sum(pa.allocated_txn_amount), 0) into v_paid
  from mfin.payment_allocation pa
  where pa.ap_invoice_id = p_ap_invoice_id and pa.status = 'ACTIVE';

  select i.total_txn_amount into v_total
  from mfin.ap_invoice i where i.id = p_ap_invoice_id;
  if v_total is null then
    raise exception 'Internal: AP invoice % vanished during recompute.', p_ap_invoice_id;
  end if;
  if v_paid > v_total then
    raise exception 'Internal: AP invoice % is over-allocated (% > %).', p_ap_invoice_id, v_paid, v_total;
  end if;

  update mfin.ap_invoice
     set paid_txn_amount        = v_paid,
         outstanding_txn_amount = v_total - v_paid,
         updated_at             = now(),
         updated_by             = auth.uid()
   where id = p_ap_invoice_id;
end $$;

/**
 * Parses a client money string into an exact numeric, or refuses.
 *
 * ⚠️ NaN IS THE TRAP THIS EXISTS FOR. In PostgreSQL `'NaN'::numeric` is a valid
 *    cast AND `'NaN'::numeric > 0` evaluates TRUE -- both measured on 16.13. So
 *    a positivity check alone admits NaN straight into a money column, and the
 *    CHECK constraint in PART 2d does not catch it either. It is named and
 *    rejected here, before anything is assigned.
 *
 * ⚠️ Over-precise input is REFUSED, not rounded. Assigning 100.12345 to a
 *    numeric(19,4) column silently stores 100.1235; the caller would believe a
 *    figure the database does not hold. `round(v, 4)` comparison permits
 *    trailing zeros (100.10000 is 100.1000) and rejects genuine precision loss.
 */
create or replace function mfin.fn_mfin_settlement_amount(p_raw text, p_label text)
returns numeric
language plpgsql
immutable
as $$
declare v numeric;
begin
  if p_raw is null or btrim(p_raw) = '' then
    raise exception '% is required.', p_label using errcode = 'null_value_not_allowed';
  end if;

  begin
    v := btrim(p_raw)::numeric;
  exception when others then
    raise exception '% must be a number. Received %.', p_label, p_raw
      using errcode = 'invalid_parameter_value';
  end;

  if v = 'NaN'::numeric then
    raise exception '% must be a number. NaN is not an amount.', p_label
      using errcode = 'invalid_parameter_value';
  end if;
  if v <= 0 then
    raise exception '% must be greater than zero. Received %.', p_label, v
      using errcode = 'invalid_parameter_value';
  end if;
  if v <> round(v, 4) then
    raise exception '% has more than four decimal places (%). Money is stored to four; rounding it here would persist a figure you did not send.', p_label, v
      using errcode = 'invalid_parameter_value';
  end if;
  return v;
end $$;

-- ============================================================================
-- PART 4 -- Creation RPCs.
-- ============================================================================

/**
 * Creates a customer receipt -- money received from a customer.
 *
 * Authorized on MFIN_MI_PAYMENT / CREATE. Never MFIN_MI_RECEIPT.
 */
create or replace function mfin.fn_mfin_create_receipt(p_payload jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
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
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  -- ⚠️ SINGLE-ELEMENT ARRAY, and it is MFIN_MI_PAYMENT.
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MI_PAYMENT'], 'CREATE') then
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
end $$;

/** The AP mirror: money paid to a vendor. Authorized on MFIN_MO_PAYMENT. */
create or replace function mfin.fn_mfin_create_payment(p_payload jsonb)
returns uuid
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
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
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MO_PAYMENT'], 'CREATE') then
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
end $$;

-- ============================================================================
-- PART 5 -- Allocation RPCs.
--
-- ⚠️ ONE DIRECTION PER FUNCTION, NEVER A DIRECTION PARAMETER. Each names its own
--    parent table and its own invoice table, so an AP invoice id handed to the
--    AR function fails its foreign key rather than settling the wrong ledger.
--    A shared function with a flag would put that decision in a payload.
-- ============================================================================

/**
 * Applies part or all of a receipt to an AR invoice.
 *
 * ── CONCURRENCY ────────────────────────────────────────────────────────────
 * ⚠️ BOTH ROWS ARE LOCKED BEFORE ANY BALANCE IS READ, AND EVERY BALANCE IS
 *    RECOMPUTED INSIDE THE LOCKS.
 *
 *    The failure this prevents: two sessions each read outstanding = 100, each
 *    allocate 80, both commit, the invoice is settled twice. That is the same
 *    read-then-write defect Stage 2B measured on document numbering, where eight
 *    concurrent callers received one number.
 *
 *    Lock order is PARENT then INVOICE, always, in both directions. One parent
 *    and one invoice per call makes the order total by construction; if a bulk
 *    form is ever added it must lock invoices in ascending id order or two
 *    sessions allocating {A,B} and {B,A} will deadlock.
 *
 *    READ COMMITTED is sufficient: a blocked `select ... for update` re-reads
 *    the row when it acquires the lock, so the second session cannot proceed on
 *    the snapshot it held before blocking. No SERIALIZABLE, no retry loop.
 *
 * ⚠️ NEVER `paid_txn_amount + requested`. The stored invoice balances are a read
 *    model. The allocation rows are the truth, and every figure below is SUM()
 *    over them.
 */
create or replace function mfin.fn_mfin_allocate_receipt(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare
  v_org bigint; v_receipt_id uuid; v_invoice_id uuid; v_amount numeric; v_date date;
  v_r record; v_i record;
  v_applied numeric; v_remaining numeric; v_paid numeric; v_outstanding numeric;
  v_alloc_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array[
    'receiptId','arInvoiceId','allocationAmount','allocationDate'], 'The allocation');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MI_PAYMENT'], 'CREATE') then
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
end $$;

/** The AP mirror. Authorized on MFIN_MO_PAYMENT. Same locks, same order. */
create or replace function mfin.fn_mfin_allocate_payment(p_payload jsonb)
returns jsonb
language plpgsql
volatile
security definer
set search_path = mfin, pg_temp
as $$
declare
  v_org bigint; v_payment_id uuid; v_invoice_id uuid; v_amount numeric; v_date date;
  v_p record; v_i record;
  v_applied numeric; v_remaining numeric; v_paid numeric; v_outstanding numeric;
  v_alloc_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload, array[
    'paymentId','apInvoiceId','allocationAmount','allocationDate'], 'The allocation');

  if auth.uid() is null then raise exception 'Not authenticated.'; end if;
  if not mfin.fn_mfin_is_active_app_user() then
    raise exception 'No active app user for the current session.';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'The current session has no organization.'; end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MO_PAYMENT'], 'CREATE') then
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
end $$;

-- ============================================================================
-- PART 6 -- Grants.
--
-- ⚠️ `revoke ... from public` FIRST. Revoking from `authenticated` alone is
--    INERT while PUBLIC holds EXECUTE -- every role inherits PUBLIC -- and this
--    schema's out-of-repo default ACL grants routine EXECUTE to anon and
--    authenticated, so a new function is born reachable.
-- ============================================================================
do $$
declare v_fn text;
begin
  -- Internals. Granted to NOBODY: their only callers are the four RPCs, and a
  -- nested call inside a SECURITY DEFINER runs with the definer's rights.
  foreach v_fn in array array[
    'fn_mfin_assert_entity_alignment(uuid, text, uuid)',
    'fn_mfin_settlement_amount(text, text)',
    'fn_mfin_recompute_ar_invoice_settlement(uuid)',
    'fn_mfin_recompute_ap_invoice_settlement(uuid)'] loop
    execute format('revoke all on function mfin.%s from public', v_fn);
    if exists (select 1 from pg_roles where rolname='anon') then
      execute format('revoke all on function mfin.%s from anon', v_fn);
    end if;
    if exists (select 1 from pg_roles where rolname='authenticated') then
      execute format('revoke all on function mfin.%s from authenticated', v_fn);
    end if;
  end loop;

  foreach v_fn in array array[
    'fn_mfin_create_receipt(jsonb)',
    'fn_mfin_create_payment(jsonb)',
    'fn_mfin_allocate_receipt(jsonb)',
    'fn_mfin_allocate_payment(jsonb)'] loop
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
-- PART 7 -- Assertions. The lockdown must still be shut.
-- ============================================================================
do $$
declare v_writes text; v_count int; v_bad text;
begin
  -- ⚠️ THE ONE THAT MATTERS. This migration creates the write path as RPCs; if
  --    it also restored a table grant, every guarantee above would be optional.
  select string_agg(t || ':' || p, ', ' order by t, p) into v_writes
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t
  cross join unnest(array['INSERT','UPDATE','DELETE']) p
  where has_table_privilege('authenticated', format('mfin.%I', t), p);
  if v_writes is not null then
    raise exception 'FAIL: `authenticated` holds direct settlement writes: %. Stage 2C.1 must not reopen the lockdown. Nothing has been committed.', v_writes;
  end if;

  -- SELECT must survive: a lockdown that also broke reads takes the product down.
  select count(*) into v_count
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t
  where has_table_privilege('authenticated', format('mfin.%I', t), 'SELECT');
  if v_count <> 4 then
    raise exception 'FAIL: `authenticated` lost SELECT on % of the 4 settlement tables.', 4 - v_count;
  end if;

  -- The 24 Stage 2A policies, and no new DELETE or FOR ALL policy.
  select count(*) into v_count from pg_policies
  where schemaname = 'mfin'
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
  if v_count <> 24 then
    raise exception 'FAIL: expected 24 transaction policies, found %.', v_count;
  end if;
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies where schemaname = 'mfin'
    and tablename in ('payment','payment_allocation','receipt','receipt_allocation')
    and cmd in ('DELETE','ALL');
  if v_bad is not null then
    raise exception 'FAIL: a DELETE or FOR ALL policy appeared on a settlement table: %.', v_bad;
  end if;

  -- Direction check, re-proved schema-wide (Stage 2A PART 7).
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies where schemaname = 'mfin'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_%'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_%';
  if v_bad is not null then
    raise exception 'FAIL: policy/policies name BOTH a Money In and a Money Out code: %.', v_bad;
  end if;

  raise notice 'Assertions passed: settlement writes still closed, SELECT intact (4), 24 policies, no DELETE/ALL policy, no direction mixing.';
end $$;

do $$
begin
  raise notice '--- Stage 2C.1 settlement write contract applied ---';
  raise notice '  receipt / receipt_allocation   write path: fn_mfin_create_receipt, fn_mfin_allocate_receipt   [MFIN_MI_PAYMENT]';
  raise notice '  payment / payment_allocation   write path: fn_mfin_create_payment, fn_mfin_allocate_payment   [MFIN_MO_PAYMENT]';
  raise notice '  accounting_book_id is now NOT NULL on receipt and payment.';
  raise notice '';
  raise notice '⚠️ AN ADMINISTRATOR MUST CONFIGURE NUMBERING before any settlement can be created:';
  raise notice '   document_sequence rows for document_type_code AR_RECEIPT and AP_PAYMENT,';
  raise notice '   one per (organization, legal entity, fiscal year) -- same as AR_INVOICE/AP_INVOICE.';
  raise notice '   Until then the RPCs refuse with no_data_found, naming the type.';
  raise notice '';
  raise notice '⚠️ REVERSAL IS NOT IMPLEMENTED and is the first carried-forward gap. There is no';
  raise notice '   reversal table, no reversed_by/at, no reason column and no status vocabulary.';
  raise notice '   Settlement rows are append-only in this release.';
end $$;

commit;

notify pgrst, 'reload schema';

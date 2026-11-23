-- Behaviour suite for 20260916100000_mfin_settlement_write_contract.sql (Stage 2C.1).
--
-- ============================================================================
-- WHAT THIS PROVES
-- ============================================================================
--   1  the schema hardening landed and the deliberate omissions are still absent
--   2  `authenticated` still cannot write a settlement table directly (42501)
--   3  fn_mfin_create_receipt  -- every server-owned field, every refusal
--   4  fn_mfin_create_payment  -- the Money Out mirror
--   5  fn_mfin_allocate_receipt / _payment -- every invariant, both directions
--   6  invoice balances are a PROJECTION of the allocation rows, not a counter
--
-- Run AFTER: fixture -> Stage 2A -> Stage 2B -> lockdown -> Stage 2C.0 -> 2C.1.
--
-- The counterfactuals, the rollback round trip and the REAL two-connection
-- concurrency race need committed state or a second backend, and live in
-- settlement_write_contract_verify.sh. Nothing here fakes concurrency.
--
-- ⚠️ Every probe signs in as a real user. A test that forgets to would run as
--    the table owner, who bypasses RLS and holds every grant, and would pass
--    against a completely open database. Check 0 asserts the sign-in works.
--
-- ── The identities, all from settlement_write_contract_fixture.sql ─────────
--     alice     org 1, everything
--     bob       org 2, everything                 <- the cross-tenant probe
--     reader    org 1, READ only on all four
--     mipay     org 1, MFIN_MI_PAYMENT only       <- may record CUSTOMER money
--     mopay     org 1, MFIN_MO_PAYMENT only       <- may record VENDOR money
--     mirecpt   org 1, MFIN_MI_RECEIPT only       <- ⚠️ MUST be able to do NEITHER
--
-- ⚠️ `mirecpt` IS THE STAGE 2C.0 REGRESSION. MFIN_MI_RECEIPT is the interface
--    whose NAME matches the `receipt` table and whose MEANING is a document
--    issued to a customer. If that user can create or allocate a receipt, the
--    correction has been undone and no other check here would notice.
--
-- Changes nothing: ends in ROLLBACK.

\set ON_ERROR_STOP on

-- ⚠️ Tallied, not merely printed. A suite whose only signal is NOTICE passes
--    when it is broken -- psql's exit status ignores notices. Every result is
--    recorded, the closing block RAISES on any failure, and it asserts the
--    expected COUNT so a check lost to an early return is itself a failure.
drop table if exists pg_temp.t_result;
create temporary table pg_temp.t_result (seq serial, pass boolean, label text);

-- ⚠️ DROPS BACK TO THE SESSION ROLE TO RECORD, THEN RESTORES IT. `authenticated`
--    has no privilege on a temporary table, so recording a result while signed
--    in raises "permission denied for table t_result". Measured on this project,
--    not theorised.
create or replace function pg_temp.ok(p_pass boolean, p_label text) returns void
language plpgsql as $$
declare v_role text := current_setting('role');
begin
  perform set_config('role', 'none', true);
  insert into pg_temp.t_result (pass, label) values (coalesce(p_pass, false), p_label);
  raise notice '%', case when coalesce(p_pass, false) then 'PASS ' else 'FAIL ' end || p_label;
  perform set_config('role', v_role, true);
end $$;

-- ============================================================================
-- ⚠️ ONE CALL PATH FOR EVERY RPC PROBE, SUCCESS AND FAILURE ALIKE.
--
--    Returns the result as text, or 'ERR|<sqlstate>|<message>'. Two helpers
--    read it. Having one path means a probe cannot accidentally run unsigned:
--    the role is set here or nowhere.
--
--    The exception handler catches EVERYTHING, so a genuine bug surfaces as an
--    ERR rather than killing the run -- which is why the assertions below name
--    a SPECIFIC sqlstate. `expect_err(..., 'ERR')` would pass on a typo.
-- ============================================================================
create or replace function pg_temp.call(p_uid text, p_fn text, p_payload jsonb)
returns text language plpgsql as $$
declare v text;
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', p_uid, true);
  execute format('select %s($1)::text', p_fn) into v using p_payload;
  perform set_config('role', 'none', true);
  return v;
exception when others then
  perform set_config('role', 'none', true);
  return 'ERR|' || sqlstate || '|' || sqlerrm;
end $$;

create or replace function pg_temp.state(p_result text) returns text
language sql immutable as $$
  select case when p_result like 'ERR|%' then split_part(p_result, '|', 2) else 'NO-ERROR' end;
$$;

create or replace function pg_temp.msg(p_result text) returns text
language sql immutable as $$
  select case when p_result like 'ERR|%'
              then substr(p_result, length(split_part(p_result,'|',1)) + length(split_part(p_result,'|',2)) + 3)
              else '' end;
$$;

-- Runs one arbitrary statement as a signed-in user; returns its SQLSTATE.
-- Used only for the direct-table-write probes, which are not RPC calls.
create or replace function pg_temp.sqlstate_of(p_uid text, p_sql text) returns text
language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', p_uid, true);
  execute p_sql;
  perform set_config('role', 'none', true);
  return 'NO-ERROR';
exception when others then
  perform set_config('role', 'none', true);
  return sqlstate;
end $$;

create or replace function pg_temp.whoami(p_uid text) returns text
language plpgsql as $$
declare v text;
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', p_uid, true);
  select current_user || '/' || coalesce(auth.uid()::text, '(none)') into v;
  perform set_config('role', 'none', true);
  return v;
end $$;

-- ── Payload builders. Every probe differs from the happy path in ONE field, ──
--    which is what makes a refusal attributable to the rule under test.
create or replace function pg_temp.rcp(
  p_le text, p_cust text, p_book text, p_period text,
  p_date text, p_ccy text, p_amt text, p_acct text)
returns jsonb language sql immutable as $$
  select jsonb_build_object(
    'legalEntityId', p_le, 'customerId', p_cust, 'accountingBookId', p_book,
    'accountingPeriodId', p_period, 'receiptDate', p_date,
    'transactionCurrencyCode', p_ccy, 'transactionAmount', p_amt,
    'paymentMethodCode', 'BANK_TRANSFER', 'bankOrCashAccountId', p_acct,
    'referenceNumber', 'REF-1');
$$;

create or replace function pg_temp.pay(
  p_le text, p_vend text, p_book text, p_period text,
  p_date text, p_ccy text, p_amt text, p_acct text)
returns jsonb language sql immutable as $$
  select jsonb_build_object(
    'legalEntityId', p_le, 'vendorId', p_vend, 'accountingBookId', p_book,
    'accountingPeriodId', p_period, 'paymentDate', p_date,
    'transactionCurrencyCode', p_ccy, 'transactionAmount', p_amt,
    'paymentMethodCode', 'BANK_TRANSFER', 'bankOrCashAccountId', p_acct,
    'referenceNumber', 'REF-1');
$$;

-- ⚠️ THE INVOICES THE ALLOCATION TESTS SETTLE ARE MADE BY STAGE 2B'S OWN RPCs,
--    not inserted by hand. An invoice written directly could carry a total that
--    disagrees with its lines, and then "the balance is right" would be measured
--    against a number no real invoice ever has. These two wrappers exist only to
--    reduce the two-argument invoice contract to the single jsonb that
--    pg_temp.call passes.
create or replace function pg_temp.mk_ar_invoice(p jsonb) returns uuid
language sql volatile as $$
  select druthion_test.fn_mfin_create_ar_invoice(
    jsonb_build_object(
      'legalEntityId', p->>'le', 'customerId', p->>'cust',
      'accountingBookId', p->>'book', 'accountingPeriodId', p->>'period',
      'paymentTermId', p->>'term', 'invoiceDate', '2026-01-05',
      'dueDate', '2026-02-04', 'transactionCurrencyCode', 'USD'),
    jsonb_build_array(jsonb_build_object(
      'description', 'Item', 'quantity', '1', 'unitPrice', p->>'price',
      'projectId', p->>'proj', 'revenueAccountId', p->>'acct')));
$$;

create or replace function pg_temp.mk_ap_invoice(p jsonb) returns uuid
language sql volatile as $$
  select druthion_test.fn_mfin_create_ap_invoice(
    jsonb_build_object(
      'legalEntityId', p->>'le', 'vendorId', p->>'vend',
      'accountingBookId', p->>'book', 'accountingPeriodId', p->>'period',
      'paymentTermId', p->>'term', 'vendorInvoiceNumber', p->>'vnum',
      'invoiceDate', '2026-01-05', 'dueDate', '2026-02-04',
      'transactionCurrencyCode', 'USD'),
    jsonb_build_array(jsonb_build_object(
      'description', 'Item', 'quantity', '1', 'unitPrice', p->>'price',
      'projectId', p->>'proj', 'expenseOrAssetAccountId', p->>'acct')));
$$;

create or replace function pg_temp.alloc_r(p_receipt uuid, p_inv uuid, p_amt text, p_date text default '2026-01-20')
returns jsonb language sql immutable as $$
  select jsonb_build_object('receiptId', p_receipt, 'arInvoiceId', p_inv,
                            'allocationAmount', p_amt, 'allocationDate', p_date);
$$;

create or replace function pg_temp.alloc_p(p_payment uuid, p_inv uuid, p_amt text, p_date text default '2026-01-20')
returns jsonb language sql immutable as $$
  select jsonb_build_object('paymentId', p_payment, 'apInvoiceId', p_inv,
                            'allocationAmount', p_amt, 'allocationDate', p_date);
$$;

begin;

-- ============================================================================
-- SECTION 0 -- the harness itself
-- ============================================================================
do $$
begin
  perform pg_temp.ok(pg_temp.whoami('aaaaaaaa-0000-4000-8000-00000000000a')
                     = 'authenticated/aaaaaaaa-0000-4000-8000-00000000000a',
    '0a probes really run as `authenticated` with a resolved auth.uid()');
  perform pg_temp.ok(current_user = session_user,
    '0b the suite itself is back on the session role between probes');
end $$;

-- ============================================================================
-- SECTION 1 -- schema hardening, grants, and the deliberate omissions
-- ============================================================================
do $$
declare v_count int; v_txt text;
begin
  -- 1a/1b the accounting book anchor
  select string_agg(table_name || ':' || data_type || ':' || is_nullable, ', ' order by table_name)
    into v_txt
  from information_schema.columns
  where table_schema = 'druthion_test' and column_name = 'accounting_book_id'
    and table_name in ('receipt','payment');
  perform pg_temp.ok(v_txt = 'payment:uuid:NO, receipt:uuid:NO',
    '1a accounting_book_id is uuid NOT NULL on both receipt and payment  [' || coalesce(v_txt,'(absent)') || ']');

  select count(*) into v_count
  from pg_constraint con
  join pg_class rel on rel.oid = con.conrelid
  join pg_class fref on fref.oid = con.confrelid
  join pg_namespace n on n.oid = rel.relnamespace
  where n.nspname = 'druthion_test' and con.contype = 'f'
    and rel.relname in ('receipt','payment') and fref.relname = 'accounting_book';
  perform pg_temp.ok(v_count = 2, '1b both accounting_book_id columns carry a FK to accounting_book');

  -- 1c/1d number uniqueness, entity-scoped exactly like the invoice mirror
  select string_agg(i.relname, ', ' order by i.relname) into v_txt
  from pg_index x join pg_class i on i.oid = x.indexrelid
  join pg_class t on t.oid = x.indrelid join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'druthion_test' and x.indisunique
    and i.relname in ('receipt_entity_number_uq','payment_entity_number_uq');
  perform pg_temp.ok(v_txt = 'payment_entity_number_uq, receipt_entity_number_uq',
    '1c both settlement number indexes exist and are UNIQUE');

  perform pg_temp.ok(
    pg_get_indexdef('druthion_test.receipt_entity_number_uq'::regclass)
      like '%(legal_entity_id, receipt_number)%',
    '1d receipt numbering is scoped to the LEGAL ENTITY, not globally unique');

  -- 1e aggregate support
  select count(*) into v_count from pg_class i
  join pg_namespace n on n.oid = i.relnamespace
  where n.nspname = 'druthion_test' and i.relkind = 'i'
    and i.relname in ('receipt_allocation_receipt_idx','receipt_allocation_ar_invoice_idx',
                      'payment_allocation_payment_idx','payment_allocation_ap_invoice_idx');
  perform pg_temp.ok(v_count = 4, '1e all four allocation aggregate indexes exist');

  -- 1f ⚠️ THE DELIBERATE ABSENCE. A pair-unique index would make a second
  --    part-payment against the same invoice impossible, and nothing else in
  --    this suite would report it -- the incremental test would just fail
  --    obscurely. Asserted as an absence so adding one is a red test, not a
  --    mystery.
  select count(*) into v_count
  from pg_index x join pg_class i on i.oid = x.indexrelid
  join pg_class t on t.oid = x.indrelid join pg_namespace n on n.oid = t.relnamespace
  where n.nspname = 'druthion_test' and x.indisunique
    and t.relname in ('receipt_allocation','payment_allocation')
    and array_length(x.indkey::int2[], 1) = 2;
  perform pg_temp.ok(v_count = 0,
    '1f NO allocation-pair UNIQUE exists -- incremental settlement stays possible');

  -- 1g the positive-amount constraints
  select count(*) into v_count from pg_constraint
  where contype = 'c' and conname in (
    'receipt_amount_positive_ck','receipt_func_amount_positive_ck','receipt_exchange_rate_positive_ck',
    'payment_amount_positive_ck','payment_func_amount_positive_ck','payment_exchange_rate_positive_ck',
    'receipt_alloc_txn_positive_ck','receipt_alloc_func_positive_ck',
    'payment_alloc_txn_positive_ck','payment_alloc_func_positive_ck');
  perform pg_temp.ok(v_count = 10, '1g all 10 positive-amount CHECK constraints exist');

  -- 1h the live shape survived the hardening
  select data_type || '/' || udt_name into v_txt from information_schema.columns
  where table_schema='druthion_test' and table_name='receipt' and column_name='receipt_number';
  perform pg_temp.ok(v_txt = 'USER-DEFINED/citext',
    '1h receipt_number is still citext -- so its unique index is case-insensitive');

  -- 1i/1j the functions
  select count(*) into v_count from unnest(array[
    'fn_mfin_create_receipt(jsonb)','fn_mfin_create_payment(jsonb)',
    'fn_mfin_allocate_receipt(jsonb)','fn_mfin_allocate_payment(jsonb)']) f
  where to_regprocedure('druthion_test.' || f) is not null;
  perform pg_temp.ok(v_count = 4, '1i all four settlement RPCs exist');

  select count(*) into v_count from unnest(array[
    'fn_mfin_assert_entity_alignment(uuid, text, uuid)','fn_mfin_settlement_amount(text, text)',
    'fn_mfin_recompute_ar_invoice_settlement(uuid)','fn_mfin_recompute_ap_invoice_settlement(uuid)']) f
  where to_regprocedure('druthion_test.' || f) is not null;
  perform pg_temp.ok(v_count = 4, '1j all four internals exist');

  -- 1k every RPC is SECURITY DEFINER with a pinned search_path
  select count(*) into v_count from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'druthion_test'
    and p.proname in ('fn_mfin_create_receipt','fn_mfin_create_payment',
                      'fn_mfin_allocate_receipt','fn_mfin_allocate_payment')
    and p.prosecdef
    and array_to_string(p.proconfig, ',') like '%search_path=druthion_test, pg_temp%';
  perform pg_temp.ok(v_count = 4,
    '1k every RPC is SECURITY DEFINER with search_path pinned to druthion_test, pg_temp');

  -- 1l ⚠️ NO RPC NAMES BOTH DIRECTIONS. fn_has_interface_privilege_in_org ORs
  --    its array, so one function mentioning both codes is the shortest path to
  --    a Money In grant paying vendors. Stage 2A asserts this for policies; the
  --    same assertion has to cover the functions or the rule has a hole.
  select string_agg(p.proname, ', ' order by p.proname) into v_txt
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'druthion_test' and p.proname like 'fn_mfin_%'
    and p.prosrc like '%MFIN_MI_%' and p.prosrc like '%MFIN_MO_%';
  perform pg_temp.ok(v_txt is null,
    '1l no MFIN function names both a Money In and a Money Out code  [' || coalesce(v_txt,'none') || ']');

  -- 1m-1p execution privileges
  select count(*) into v_count from unnest(array[
    'fn_mfin_create_receipt(jsonb)','fn_mfin_create_payment(jsonb)',
    'fn_mfin_allocate_receipt(jsonb)','fn_mfin_allocate_payment(jsonb)']) f
  where has_function_privilege('authenticated', 'druthion_test.' || f, 'EXECUTE');
  perform pg_temp.ok(v_count = 4, '1m `authenticated` may EXECUTE all four RPCs');

  select count(*) into v_count from unnest(array[
    'fn_mfin_assert_entity_alignment(uuid, text, uuid)','fn_mfin_settlement_amount(text, text)',
    'fn_mfin_recompute_ar_invoice_settlement(uuid)','fn_mfin_recompute_ap_invoice_settlement(uuid)']) f
  where has_function_privilege('authenticated', 'druthion_test.' || f, 'EXECUTE');
  perform pg_temp.ok(v_count = 0,
    '1n `authenticated` may EXECUTE NONE of the internals -- the recompute is not callable directly');

  select count(*) into v_count from unnest(array[
    'fn_mfin_create_receipt(jsonb)','fn_mfin_create_payment(jsonb)',
    'fn_mfin_allocate_receipt(jsonb)','fn_mfin_allocate_payment(jsonb)',
    'fn_mfin_recompute_ar_invoice_settlement(uuid)']) f
  where has_function_privilege('anon', 'druthion_test.' || f, 'EXECUTE');
  perform pg_temp.ok(v_count = 0, '1o `anon` may EXECUTE none of them');

  select count(*) into v_count
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  cross join lateral aclexplode(p.proacl) a
  where n.nspname = 'druthion_test' and a.grantee = 0   -- 0 is PUBLIC
    and p.proname in ('fn_mfin_create_receipt','fn_mfin_create_payment',
                      'fn_mfin_allocate_receipt','fn_mfin_allocate_payment',
                      'fn_mfin_assert_entity_alignment','fn_mfin_settlement_amount',
                      'fn_mfin_recompute_ar_invoice_settlement','fn_mfin_recompute_ap_invoice_settlement');
  perform pg_temp.ok(v_count = 0, '1p PUBLIC holds no privilege on any Stage 2C.1 function');

  -- 1q-1s the lockdown and Stage 2C.0, still standing
  select count(*) into v_count
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t
  cross join unnest(array['INSERT','UPDATE','DELETE']) p
  where has_table_privilege('authenticated', format('druthion_test.%I', t), p);
  perform pg_temp.ok(v_count = 0,
    '1q `authenticated` holds NO direct INSERT/UPDATE/DELETE on the four settlement tables');

  select count(*) into v_count
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t
  where has_table_privilege('authenticated', format('druthion_test.%I', t), 'SELECT');
  perform pg_temp.ok(v_count = 4, '1r SELECT survived on all four -- the read path is intact');

  select count(*) into v_count from pg_policies
  where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';
  perform pg_temp.ok(v_count = 6, '1s Stage 2C.0 intact: 6 AR settlement policies name MFIN_MI_PAYMENT');

  select count(*) into v_count from pg_policies
  where schemaname='druthion_test' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'')||' '||coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';
  perform pg_temp.ok(v_count = 0, '1t and NOT ONE still names MFIN_MI_RECEIPT');
end $$;

-- ============================================================================
-- SECTION 2 -- the direct-write lockdown, probed as a fully-privileged user
--
-- ⚠️ ALICE HOLDS FULL_ACCESS ON EVERY MFIN INTERFACE. If the refusals below
--    came from RLS they would be silent zero-row results; 42501 proves they
--    come from the missing TABLE GRANT, which is the only refusal a client
--    cannot mistake for "no matching rows".
-- ============================================================================
do $$
declare
  ALICE constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  v_le  constant text := '00000000-0000-4000-8000-0000000001a1';
begin
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE, format($q$
      insert into druthion_test.receipt (organization_id, legal_entity_id, customer_id,
        receipt_number, receipt_date, accounting_period_id, accounting_book_id,
        transaction_currency_code, functional_currency_code, exchange_rate_date,
        exchange_rate_source, transaction_amount, functional_amount, payment_method_code,
        bank_or_cash_account_id, status_code, created_by, updated_by)
      values (1, %L, '00000000-0000-4000-8000-0000000008a1', 'HAND-1', date '2026-01-01',
        '00000000-0000-4000-8000-0000000004a1', '00000000-0000-4000-8000-0000000005a1',
        'USD','USD', date '2026-01-01', 'HAND', 1, 1, 'CASH',
        '00000000-0000-4000-8000-0000000007a1', 'DRAFT', %L, %L)$q$, v_le, ALICE, ALICE)) = '42501',
    '2a direct INSERT into receipt raises 42501');

  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'update druthion_test.receipt set transaction_amount = 1') = '42501',
    '2b direct UPDATE of receipt raises 42501');
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'delete from druthion_test.receipt') = '42501',
    '2c direct DELETE from receipt raises 42501');
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount, allocation_date, created_by, updated_by) values (gen_random_uuid(), gen_random_uuid(), 1, 1, date ''2026-01-01'', null, null)') = '42501',
    '2d direct INSERT into receipt_allocation raises 42501');
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'update druthion_test.receipt_allocation set allocated_txn_amount = 1') = '42501',
    '2e direct UPDATE of receipt_allocation raises 42501');
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'update druthion_test.payment set transaction_amount = 1') = '42501',
    '2f direct UPDATE of payment raises 42501');
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'delete from druthion_test.payment_allocation') = '42501',
    '2g direct DELETE from payment_allocation raises 42501');

  -- ⚠️ And the other half: reads must NOT have been broken by any of it.
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'select count(*) from druthion_test.receipt') = 'NO-ERROR',
    '2h SELECT on receipt still works for an entitled user');
  perform pg_temp.ok(pg_temp.sqlstate_of(ALICE,
    'select count(*) from druthion_test.payment_allocation') = 'NO-ERROR',
    '2i SELECT on payment_allocation still works');
end $$;

-- ============================================================================
-- SECTION 3 -- fn_mfin_create_receipt
-- ============================================================================
do $$
declare
  ALICE   constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  BOB     constant text := 'bbbbbbbb-0000-4000-8000-00000000000b';
  READER  constant text := 'cccccccc-0000-4000-8000-00000000000c';
  MIPAY   constant text := 'dddddddd-0000-4000-8000-00000000000d';
  MOPAY   constant text := 'eeeeeeee-0000-4000-8000-00000000000e';
  MIRECPT constant text := 'ffffffff-0000-4000-8000-00000000000f';
  LE1A  constant text := '00000000-0000-4000-8000-0000000001a1';
  LE1B  constant text := '00000000-0000-4000-8000-0000000001b1';
  LE2   constant text := '00000000-0000-4000-8000-000000000201';
  P1A   constant text := '00000000-0000-4000-8000-0000000004a1';
  P1B   constant text := '00000000-0000-4000-8000-0000000004b1';
  BK1A  constant text := '00000000-0000-4000-8000-0000000005a1';
  BK1AE constant text := '00000000-0000-4000-8000-0000000005a3';
  BK1B  constant text := '00000000-0000-4000-8000-0000000005b1';
  BK2   constant text := '00000000-0000-4000-8000-000000000502';
  AC1A  constant text := '00000000-0000-4000-8000-0000000007a1';
  AC1B  constant text := '00000000-0000-4000-8000-0000000007b1';
  AC2   constant text := '00000000-0000-4000-8000-000000000702';
  C1A   constant text := '00000000-0000-4000-8000-0000000008a1';
  C1AN  constant text := '00000000-0000-4000-8000-0000000008a0';
  C1B   constant text := '00000000-0000-4000-8000-0000000008b1';
  C2    constant text := '00000000-0000-4000-8000-000000000802';
  r text; v_id uuid; v record; v_txt text; v_num numeric; v_n int;
begin
  -- ── 3a-3l the happy path, field by field ─────────────────────────────────
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-10', 'USD', '250.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
    '3a a valid same-currency receipt is created  [' || pg_temp.msg(r) || ']');
  v_id := r::uuid;
  select * into v from druthion_test.receipt r2 where r2.id = v_id;

  perform pg_temp.ok(v.organization_id = 1,
    '3b organization_id is derived from the session, never supplied');
  perform pg_temp.ok(v.receipt_number::text = 'RCT-2026-000001',
    '3c receipt_number is server-issued from document_sequence  [' || coalesce(v.receipt_number::text,'null') || ']');
  perform pg_temp.ok(v.transaction_amount = 250.0000,
    '3d transaction_amount is stored exactly as sent');
  perform pg_temp.ok(v.functional_amount = v.transaction_amount,
    '3e functional_amount is derived server-side and equals the transaction amount');
  perform pg_temp.ok(v.exchange_rate = 1 and v.exchange_rate_source = 'SAME_CURRENCY'
                     and v.exchange_rate_date = date '2026-01-10',
    '3f every FX field is server-owned: rate 1, source SAME_CURRENCY, date = receipt date');
  perform pg_temp.ok(btrim(v.functional_currency_code) = 'USD' and btrim(v.transaction_currency_code) = 'USD',
    '3g functional currency comes from the accounting book');
  perform pg_temp.ok(v.status_code = 'DRAFT' and v.status = 'ACTIVE',
    '3h status_code DRAFT / status ACTIVE, both server-owned');
  perform pg_temp.ok(v.created_by::text = ALICE and v.updated_by::text = ALICE,
    '3i created_by and updated_by are the calling user');
  perform pg_temp.ok(v.accounting_book_id::text = BK1A,
    '3j ⚠️ the accounting book is PERSISTED, not accepted and discarded');
  perform pg_temp.ok(v.posted_journal_entry_id is null,
    '3k posted_journal_entry_id is null -- creation does not post');
  perform pg_temp.ok(v.reference_number = 'REF-1', '3l the client reference is stored verbatim');

  -- 3m the sequence really advances
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-11', 'USD', '10.0000', AC1A));
  select receipt_number::text into v_txt from druthion_test.receipt where id = r::uuid;
  perform pg_temp.ok(v_txt = 'RCT-2026-000002', '3m the next receipt takes the next number');

  -- ── 3n-3q authorization. THE STAGE 2C.0 REGRESSION LIVES HERE. ───────────
  r := pg_temp.call(MIPAY, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
    '3n MFIN_MI_PAYMENT alone IS sufficient to record customer money  [' || pg_temp.msg(r) || ']');

  r := pg_temp.call(MIRECPT, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3o ⚠️ MFIN_MI_RECEIPT alone is NOT sufficient -- the Stage 2C.0 regression');

  r := pg_temp.call(MOPAY, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3p a Money Out grant cannot record customer money -- the directions are not ORed');

  r := pg_temp.call(READER, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501', '3q READ without CREATE is refused');

  -- ── 3r-3x tenancy and entity alignment ───────────────────────────────────
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C2, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3r a customer from another organization is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1B, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3s ⚠️ same tenant, WRONG LEGAL ENTITY customer is refused -- the check the invoice RPCs skip');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1B, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3t an accounting book belonging to another legal entity is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK2, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3u an accounting book from another organization is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1B, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3v an accounting period of another legal entity is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1B));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3w a bank account of another legal entity is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC2));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3x a bank account from another organization is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE2, C2, BK2, '00000000-0000-4000-8000-000000000402', '2026-01-12', 'USD', '5.0000', AC2));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '3y a wholly cross-tenant payload is refused at the legal entity');

  -- ⚠️ 3z THE DOCUMENTED CONCESSION, TESTED RATHER THAN ASSUMED. A customer
  --    with no legal entity is unverifiable, not verified, and the contract
  --    permits it because real rows leave the column empty.
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1AN, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
    '3z a customer with NULL legal_entity_id is permitted -- unverifiable, not verified');

  -- ── 4a-4h amounts ────────────────────────────────────────────────────────
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '0', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '4a a zero amount is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '-5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '4b a negative amount is refused');

  -- ⚠️ 4c THE ONE THAT A POSITIVITY CHECK ALONE WOULD MISS. In PostgreSQL
  --    'NaN'::numeric is a valid cast AND 'NaN' > 0 is TRUE, so the CHECK
  --    constraint would not catch it either.
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', 'NaN', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023',
    '4c ⚠️ NaN is refused -- `NaN > 0` is TRUE, so positivity alone would admit it');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', 'ten pounds', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '4d a non-numeric amount is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22004', '4e a missing amount is refused as null');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '100.12345', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023',
    '4f ⚠️ over-precise money is REFUSED, not silently rounded to 100.1235');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '100.10000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
    '4g but trailing zeros are NOT over-precision -- 100.10000 is accepted');
  select transaction_amount into v_num from druthion_test.receipt where id = r::uuid;
  perform pg_temp.ok(v_num = 100.1000, '4h ...and stored as 100.1000');

  -- ── 4i-4l the rest of the contract surface ───────────────────────────────
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1AE, P1A, '2026-01-12', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '0A000',
    '4i a book reporting in EUR refuses a USD receipt with feature_not_supported');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A)
         || jsonb_build_object('receiptNumber', 'MINE-1'));
  perform pg_temp.ok(pg_temp.state(r) = '22023',
    '4j a client-supplied receiptNumber is REFUSED, not ignored');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-12', 'USD', '5.0000', AC1A) - 'paymentMethodCode');
  perform pg_temp.ok(pg_temp.state(r) <> 'NO-ERROR', '4k a missing payment method is refused');

  -- ⚠️ 4l ENTITY 1B HAS NO AR_RECEIPT SEQUENCE. This is what an unconfigured
  --    tenant actually hits, and the refusal must name the document type rather
  --    than surface as a null-number insert.
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE1B, C1B, BK1B, P1B, '2026-01-12', 'USD', '5.0000', AC1B));
  perform pg_temp.ok(pg_temp.msg(r) like '%AR_RECEIPT%',
    '4l an entity with no AR_RECEIPT sequence is refused, naming the type  [' || pg_temp.msg(r) || ']');

  -- 4m cross-tenant isolation of the number series
  r := pg_temp.call(BOB, 'druthion_test.fn_mfin_create_receipt',
         pg_temp.rcp(LE2, C2, BK2, '00000000-0000-4000-8000-000000000402', '2026-01-12', 'USD', '7.0000', AC2));
  select receipt_number::text into v_txt from druthion_test.receipt where id = r::uuid;
  perform pg_temp.ok(v_txt = 'RCT2-2026-000001',
    '4m the other tenant''s series is independent  [' || coalesce(v_txt,'(failed)') || ']');

  select count(*) into v_n from druthion_test.receipt;
  perform pg_temp.ok(v_n = 6,
    '4n exactly the 6 successful creations exist -- no refusal wrote a row  [' || v_n || ']');
end $$;

-- ============================================================================
-- SECTION 5 -- fn_mfin_create_payment, the Money Out mirror
-- ============================================================================
do $$
declare
  ALICE   constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  MIPAY   constant text := 'dddddddd-0000-4000-8000-00000000000d';
  MOPAY   constant text := 'eeeeeeee-0000-4000-8000-00000000000e';
  MIRECPT constant text := 'ffffffff-0000-4000-8000-00000000000f';
  LE1A  constant text := '00000000-0000-4000-8000-0000000001a1';
  P1A   constant text := '00000000-0000-4000-8000-0000000004a1';
  BK1A  constant text := '00000000-0000-4000-8000-0000000005a1';
  BK1AE constant text := '00000000-0000-4000-8000-0000000005a3';
  AC1A  constant text := '00000000-0000-4000-8000-0000000007a1';
  V1A   constant text := '00000000-0000-4000-8000-0000000009a1';
  V1B   constant text := '00000000-0000-4000-8000-0000000009b1';
  V2    constant text := '00000000-0000-4000-8000-000000000902';
  r text; v record;
begin
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', '400.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
    '5a a valid vendor payment is created  [' || pg_temp.msg(r) || ']');
  select * into v from druthion_test.payment where id = r::uuid;
  perform pg_temp.ok(v.payment_number::text = 'PAY-000001',
    '5b payment_number is server-issued, NEVER reset frequency  [' || coalesce(v.payment_number::text,'null') || ']');
  perform pg_temp.ok(v.organization_id = 1 and v.transaction_amount = 400.0000
                     and v.functional_amount = 400.0000 and v.exchange_rate = 1
                     and v.exchange_rate_source = 'SAME_CURRENCY',
    '5c organization, amounts and FX fields are all server-owned');
  perform pg_temp.ok(v.accounting_book_id::text = BK1A and v.status_code = 'DRAFT'
                     and v.status = 'ACTIVE' and v.created_by::text = ALICE,
    '5d book persisted, status DRAFT/ACTIVE, audit fields from the session');

  r := pg_temp.call(MOPAY, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR', '5e MFIN_MO_PAYMENT alone is sufficient');

  r := pg_temp.call(MIPAY, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '5f ⚠️ a Money In grant cannot pay a vendor -- the mirror of 3p');

  r := pg_temp.call(MIRECPT, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501', '5g MFIN_MI_RECEIPT cannot pay a vendor either');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V2, BK1A, P1A, '2026-01-10', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501', '5h a vendor from another organization is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1B, BK1A, P1A, '2026-01-10', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '42501', '5i a vendor of another legal entity is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', '0.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '5j a zero payment is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', 'NaN', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '5k NaN is refused on the payment side too');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1AE, P1A, '2026-01-10', 'USD', '5.0000', AC1A));
  perform pg_temp.ok(pg_temp.state(r) = '0A000', '5l a EUR book refuses a USD payment');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
         pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-10', 'USD', '5.0000', AC1A)
         || jsonb_build_object('functionalAmount', '1.00'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '5m a client-supplied functionalAmount is refused');
end $$;

-- ============================================================================
-- SECTION 6 -- fn_mfin_allocate_receipt
-- ============================================================================
do $$
declare
  ALICE   constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  BOB     constant text := 'bbbbbbbb-0000-4000-8000-00000000000b';
  MIPAY   constant text := 'dddddddd-0000-4000-8000-00000000000d';
  MOPAY   constant text := 'eeeeeeee-0000-4000-8000-00000000000e';
  MIRECPT constant text := 'ffffffff-0000-4000-8000-00000000000f';
  LE1A  constant text := '00000000-0000-4000-8000-0000000001a1';
  LE1B  constant text := '00000000-0000-4000-8000-0000000001b1';
  P1A   constant text := '00000000-0000-4000-8000-0000000004a1';
  P1A2  constant text := '00000000-0000-4000-8000-0000000004a2';
  P1B   constant text := '00000000-0000-4000-8000-0000000004b1';
  BK1A  constant text := '00000000-0000-4000-8000-0000000005a1';
  BK1A2 constant text := '00000000-0000-4000-8000-0000000005a2';
  BK1B  constant text := '00000000-0000-4000-8000-0000000005b1';
  AC1A  constant text := '00000000-0000-4000-8000-0000000007a1';
  AC1B  constant text := '00000000-0000-4000-8000-0000000007b1';
  RV1A  constant text := '00000000-0000-4000-8000-0000000007a9';
  RV1B  constant text := '00000000-0000-4000-8000-0000000007b9';
  C1A   constant text := '00000000-0000-4000-8000-0000000008a1';
  C1A2  constant text := '00000000-0000-4000-8000-0000000008a2';
  C1B   constant text := '00000000-0000-4000-8000-0000000008b1';
  PT1   constant text := '00000000-0000-4000-8000-00000000000a';
  PJ1   constant text := '00000000-0000-4000-8000-00000000000c';
  r text; j jsonb; v record;
  inv100 uuid; inv50 uuid; inv_other_cust uuid; inv_b uuid; inv_book2 uuid; inv_auth uuid;
  rcp100 uuid; rcp_feb uuid; rcp_book2 uuid; rcp_big uuid; rcp_small uuid;
  v_n int; v_num numeric;
begin
  -- ── Material. Invoices via the Stage 2B RPCs, receipts via Stage 2C.1. ───
  inv100 := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
    jsonb_build_object('le',LE1A,'cust',C1A,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',RV1A,'price','100.0000'))::uuid;
  inv50 := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
    jsonb_build_object('le',LE1A,'cust',C1A,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',RV1A,'price','50.0000'))::uuid;
  inv_other_cust := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
    jsonb_build_object('le',LE1A,'cust',C1A2,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',RV1A,'price','100.0000'))::uuid;
  inv_book2 := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
    jsonb_build_object('le',LE1A,'cust',C1A,'book',BK1A2,'period',P1A,'term',PT1,'proj',PJ1,'acct',RV1A,'price','100.0000'))::uuid;
  inv_b := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
    jsonb_build_object('le',LE1B,'cust',C1B,'book',BK1B,'period',P1B,'term',PT1,'proj',PJ1,'acct',RV1B,'price','100.0000'))::uuid;

  -- ⚠️ A SEPARATE, UNSETTLED INVOICE FOR THE AUTHORIZATION PROBES. Reusing a
  --    fully-settled one would have the amount rules answer before the
  --    entitlement rules do, and "MFIN_MI_PAYMENT may allocate" would be green
  --    on a refusal that had nothing to do with entitlement.
  inv_auth := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
    jsonb_build_object('le',LE1A,'cust',C1A,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',RV1A,'price','100.0000'))::uuid;

  rcp100 := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
    pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-15', 'USD', '100.0000', AC1A))::uuid;
  rcp_feb := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
    pg_temp.rcp(LE1A, C1A, BK1A, P1A2, '2026-02-15', 'USD', '100.0000', AC1A))::uuid;
  rcp_book2 := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
    pg_temp.rcp(LE1A, C1A, BK1A2, P1A, '2026-01-15', 'USD', '100.0000', AC1A))::uuid;
  rcp_small := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
    pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-15', 'USD', '30.0000', AC1A))::uuid;
  -- ⚠️ 200, NOT 100. The parent-remaining check runs BEFORE the invoice-remaining
  --    check, so probing the invoice limit with a receipt that happens to have
  --    the same amount left would be answered by the wrong rule and the test
  --    would pass while proving nothing. This receipt always has more left than
  --    the invoice has outstanding, which makes 6f/6g attributable.
  rcp_big := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
    pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-15', 'USD', '200.0000', AC1A))::uuid;

  -- ── 6a-6d the incremental settlement story ───────────────────────────────
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp100, inv100, '40.0000'));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR', '6a a partial allocation succeeds  [' || pg_temp.msg(r) || ']');
  j := r::jsonb;
  select total_txn_amount, paid_txn_amount, outstanding_txn_amount into v
  from druthion_test.ar_invoice where id = inv100;
  perform pg_temp.ok(v.paid_txn_amount = 40 and v.outstanding_txn_amount = 60,
    '6b the invoice is 40 paid / 60 outstanding');
  perform pg_temp.ok(j->>'invoicePaid' = '40.0000' and j->>'invoiceOutstanding' = '60.0000',
    '6c the returned figures are READ BACK from the row, not computed by the caller');
  perform pg_temp.ok(j->>'receiptApplied' = '40.0000' and j->>'receiptUnapplied' = '60.0000',
    '6d the receipt reports 40 applied / 60 unapplied');

  -- 6e ⚠️ THE SAME PAIR AGAIN. This is what the absent pair-unique index buys.
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp100, inv100, '30.0000'));
  select paid_txn_amount, outstanding_txn_amount into v from druthion_test.ar_invoice where id = inv100;
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR' and v.paid_txn_amount = 70,
    '6e ⚠️ a SECOND part-payment of the same (receipt, invoice) pair is legitimate and lands');

  -- 6f the invoice cannot be over-allocated
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_big, inv100, '31.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '22023',
    '6f 31 against 30 outstanding is refused -- the INVOICE remaining check');
  perform pg_temp.ok(pg_temp.msg(r) like '%outstanding 30.0000%',
    '6g ...and the message names the actual outstanding figure  [' || pg_temp.msg(r) || ']');

  -- 6h settle it exactly to zero
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp100, inv100, '30.0000'));
  select paid_txn_amount, outstanding_txn_amount, total_txn_amount, status_code
    into v from druthion_test.ar_invoice where id = inv100;
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR' and v.paid_txn_amount = 100 and v.outstanding_txn_amount = 0,
    '6h the invoice settles exactly to zero outstanding');
  perform pg_temp.ok(v.total_txn_amount = 100,
    '6i ⚠️ total_txn_amount was NEVER touched -- Stage 2B owns it');
  perform pg_temp.ok(v.status_code = 'DRAFT',
    '6j ⚠️ reaching zero outstanding is NOT a status transition -- still DRAFT');

  -- 6k the parent cannot be over-applied
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp100, inv50, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '22023',
    '6k a fully-applied receipt has nothing left -- the PARENT remaining check');
  perform pg_temp.ok(pg_temp.msg(r) like '%remaining 0.0000%',
    '6l ...and the message names the remaining figure  [' || pg_temp.msg(r) || ']');

  -- 6m one receipt across two invoices
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv50, '20.0000'));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR', '6m one receipt can settle a second invoice');
  -- 6n one invoice from two receipts
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_small, inv50, '30.0000'));
  select paid_txn_amount, outstanding_txn_amount into v from druthion_test.ar_invoice where id = inv50;
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR' and v.paid_txn_amount = 50 and v.outstanding_txn_amount = 0,
    '6n and one invoice can be settled by two different receipts');

  -- ⚠️ 6o CROSS-PERIOD SETTLEMENT IS LEGITIMATE. rcp_feb sits in the February
  --    period and inv50 in January. The contract deliberately imposes no
  --    period-equality rule, and this is the evidence for that decision rather
  --    than a claim about it.
  perform pg_temp.ok(exists (
    select 1 from druthion_test.receipt_allocation ra
    join druthion_test.receipt rc on rc.id = ra.receipt_id
    where ra.ar_invoice_id = inv50 and rc.accounting_period_id::text = P1A2),
    '6o ⚠️ a February receipt settles a January invoice -- no guessed period rule');

  -- ── 6p-6v the invariants ─────────────────────────────────────────────────
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_other_cust, '10.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '6p ⚠️ one customer''s money cannot settle another customer''s invoice');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_b, '10.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '6q a receipt cannot settle an invoice of a different legal entity');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_book2, '10.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '6r same entity, DIFFERENT ACCOUNTING BOOK is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv50, '0'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '6s a zero allocation is refused');
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv50, '-1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '6t a negative allocation is refused');
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv50, 'NaN'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '6u NaN is refused on the allocation path too');
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv50, '1.000001'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '6v an over-precise allocation is refused');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt',
         pg_temp.alloc_r(gen_random_uuid(), inv50, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '23503', '6w a receipt that does not exist is refused');

  -- ── 6x-6z authorization on the allocation path ───────────────────────────
  r := pg_temp.call(MIPAY, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_auth, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
    '6x MFIN_MI_PAYMENT may apply customer money  [' || pg_temp.msg(r) || ']');
  r := pg_temp.call(MIRECPT, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_auth, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '42501',
    '6y ⚠️ MFIN_MI_RECEIPT may NOT apply customer money -- the Stage 2C.0 regression, allocation half');
  r := pg_temp.call(MOPAY, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_auth, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '42501', '6z a Money Out grant may not apply customer money');

  -- 6aa cross-tenant
  r := pg_temp.call(BOB, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv_auth, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '42501', '6aa another tenant cannot allocate these rows at all');

  -- 6ab allocated_func_amount is server-derived, never client-supplied
  select allocated_txn_amount, allocated_func_amount into v
  from druthion_test.receipt_allocation where receipt_id = rcp100 order by created_at limit 1;
  perform pg_temp.ok(v.allocated_func_amount = v.allocated_txn_amount,
    '6ab allocated_func_amount is derived server-side and equals the txn amount');

  -- 6ac an unknown key is refused
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt',
         pg_temp.alloc_r(rcp_feb, inv50, '1.0000') || jsonb_build_object('allocatedFuncAmount','99'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '6ac an unknown allocation key is refused');

  -- 6ad ⚠️ CURRENCY MISMATCH. Unreachable through the RPCs, because currency is
  --     derived from the book and the book must match -- so the only way to
  --     exercise the guard is to force the state the guard exists for. It is a
  --     defence against a book whose currency was changed after the fact.
  perform set_config('role','none',true);
  update druthion_test.receipt set transaction_currency_code = 'EUR' where id = rcp_small;
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_small, inv50, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '0A000',
    '6ad a currency mismatch between receipt and invoice is refused  [' || pg_temp.state(r) || ']');
  update druthion_test.receipt set transaction_currency_code = 'USD' where id = rcp_small;

  -- 6ae an inactive parent is refused
  update druthion_test.receipt set status = 'INACTIVE' where id = rcp_feb;
  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_feb, inv50, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) <> 'NO-ERROR' and pg_temp.msg(r) like '%not active%',
    '6ae a non-ACTIVE receipt cannot be allocated  [' || pg_temp.msg(r) || ']');
  update druthion_test.receipt set status = 'ACTIVE' where id = rcp_feb;

  -- ── 6ag-6ai exact decimal behaviour ──────────────────────────────────────
  declare
    inv_dec uuid; rcp_dec uuid;
  begin
    inv_dec := pg_temp.call(ALICE, 'pg_temp.mk_ar_invoice',
      jsonb_build_object('le',LE1A,'cust',C1A,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',RV1A,'price','99.9999'))::uuid;
    rcp_dec := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_receipt',
      pg_temp.rcp(LE1A, C1A, BK1A, P1A, '2026-01-15', 'USD', '99.9999', AC1A))::uuid;
    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_dec, inv_dec, '33.3333'));
    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_dec, inv_dec, '33.3333'));
    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_dec, inv_dec, '33.3333'));
    select paid_txn_amount, outstanding_txn_amount into v from druthion_test.ar_invoice where id = inv_dec;
    perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR' and v.paid_txn_amount = 99.9999 and v.outstanding_txn_amount = 0,
      '6ag three allocations of 33.3333 settle 99.9999 to exactly zero -- no drift');

    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_receipt', pg_temp.alloc_r(rcp_dec, inv_dec, '0.0001'));
    perform pg_temp.ok(pg_temp.state(r) = '22023',
      '6ah and one more ten-thousandth is refused -- the boundary is exact, not approximate');
  end;

  -- 6ai every allocation row that exists came from an accepted call
  select count(*) into v_n from druthion_test.receipt_allocation;
  perform pg_temp.ok(v_n = 9, '6ai exactly 9 receipt_allocation rows exist -- no refusal wrote one  [' || v_n || ']');
end $$;

-- ============================================================================
-- SECTION 7 -- fn_mfin_allocate_payment, the Money Out mirror
-- ============================================================================
do $$
declare
  ALICE   constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  MIPAY   constant text := 'dddddddd-0000-4000-8000-00000000000d';
  MOPAY   constant text := 'eeeeeeee-0000-4000-8000-00000000000e';
  LE1A  constant text := '00000000-0000-4000-8000-0000000001a1';
  P1A   constant text := '00000000-0000-4000-8000-0000000004a1';
  BK1A  constant text := '00000000-0000-4000-8000-0000000005a1';
  BK1A2 constant text := '00000000-0000-4000-8000-0000000005a2';
  AC1A  constant text := '00000000-0000-4000-8000-0000000007a1';
  EX1A  constant text := '00000000-0000-4000-8000-0000000007a9';
  V1A   constant text := '00000000-0000-4000-8000-0000000009a1';
  V1A2  constant text := '00000000-0000-4000-8000-0000000009a2';
  PT1   constant text := '00000000-0000-4000-8000-00000000000a';
  PJ1   constant text := '00000000-0000-4000-8000-00000000000c';
  r text; j jsonb; v record;
  api uuid; api2 uuid; api_other uuid; api_book2 uuid; pmt uuid; pmt_big uuid;
begin
  api := pg_temp.call(ALICE, 'pg_temp.mk_ap_invoice',
    jsonb_build_object('le',LE1A,'vend',V1A,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',EX1A,'price','100.0000','vnum','V-1'))::uuid;
  api_other := pg_temp.call(ALICE, 'pg_temp.mk_ap_invoice',
    jsonb_build_object('le',LE1A,'vend',V1A2,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',EX1A,'price','100.0000','vnum','V-2'))::uuid;
  api_book2 := pg_temp.call(ALICE, 'pg_temp.mk_ap_invoice',
    jsonb_build_object('le',LE1A,'vend',V1A,'book',BK1A2,'period',P1A,'term',PT1,'proj',PJ1,'acct',EX1A,'price','100.0000','vnum','V-3'))::uuid;
  api2 := pg_temp.call(ALICE, 'pg_temp.mk_ap_invoice',
    jsonb_build_object('le',LE1A,'vend',V1A,'book',BK1A,'period',P1A,'term',PT1,'proj',PJ1,'acct',EX1A,'price','100.0000','vnum','V-4'))::uuid;
  pmt := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
    pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-15', 'USD', '100.0000', AC1A))::uuid;
  -- ⚠️ The AP twin of rcp_big, for the same reason: the invoice-remaining check
  --    must be reached with a parent that is nowhere near exhausted.
  pmt_big := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
    pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-15', 'USD', '200.0000', AC1A))::uuid;

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt, api, '60.0000'));
  perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR', '7a a partial payment allocation succeeds  [' || pg_temp.msg(r) || ']');
  j := r::jsonb;
  select total_txn_amount, paid_txn_amount, outstanding_txn_amount into v
  from druthion_test.ap_invoice where id = api;
  perform pg_temp.ok(v.paid_txn_amount = 60 and v.outstanding_txn_amount = 40 and v.total_txn_amount = 100,
    '7b the AP invoice is 60 paid / 40 outstanding, total untouched');
  perform pg_temp.ok(j->>'invoicePaid' = '60.0000' and j->>'paymentUnapplied' = '40.0000',
    '7c the returned figures are read back from the row');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt_big, api, '41.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '22023',
    '7d 41 against 40 outstanding is refused -- the INVOICE remaining check');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt, api, '40.0000'));
  -- ⚠️ FULL SETTLEMENT CLOSES THE BILL, ASSERTED RATHER THAN IMPLIED. 7d proves
  --    41 is refused and 7e proves the PAYMENT is exhausted; neither says the
  --    INVOICE reached zero. A contract where the last allocation is accepted
  --    but the balance is not written would pass both of those and leave a paid
  --    bill showing money owed.
  select total_txn_amount, paid_txn_amount, outstanding_txn_amount into v
  from druthion_test.ap_invoice where id = api;
  perform pg_temp.ok(v.paid_txn_amount = 100 and v.outstanding_txn_amount = 0 and v.total_txn_amount = 100,
    '7d2 ⚠️ the final allocation closes the bill: 100 paid / 0 outstanding, total untouched');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt, api2, '1.0000'));
  perform pg_temp.ok(pg_temp.state(r) = '22023' and pg_temp.msg(r) like '%remaining 0.0000%',
    '7e a fully-applied payment has nothing left -- the PARENT remaining check  [' || pg_temp.msg(r) || ']');

  r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt, api2, '0'));
  perform pg_temp.ok(pg_temp.state(r) = '22023', '7f a zero payment allocation is refused');

  declare pmt2 uuid;
  begin
    pmt2 := pg_temp.call(ALICE, 'druthion_test.fn_mfin_create_payment',
      pg_temp.pay(LE1A, V1A, BK1A, P1A, '2026-01-16', 'USD', '50.0000', AC1A))::uuid;
    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt2, api_other, '10.0000'));
    perform pg_temp.ok(pg_temp.state(r) = '42501',
      '7g ⚠️ one vendor''s payment cannot settle another vendor''s invoice');

    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt2, api_book2, '10.0000'));
    perform pg_temp.ok(pg_temp.state(r) = '42501', '7h a different accounting book is refused');

    r := pg_temp.call(MOPAY, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt2, api2, '10.0000'));
    perform pg_temp.ok(pg_temp.state(r) = 'NO-ERROR',
      '7i MFIN_MO_PAYMENT may apply vendor money  [' || pg_temp.msg(r) || ']');

    r := pg_temp.call(MIPAY, 'druthion_test.fn_mfin_allocate_payment', pg_temp.alloc_p(pmt2, api2, '10.0000'));
    perform pg_temp.ok(pg_temp.state(r) = '42501',
      '7j ⚠️ MFIN_MI_PAYMENT may NOT apply vendor money -- the directions stay apart');

    r := pg_temp.call(ALICE, 'druthion_test.fn_mfin_allocate_payment',
           jsonb_build_object('paymentId', pmt2, 'arInvoiceId', api2, 'allocationAmount','1.0000','allocationDate','2026-01-20'));
    perform pg_temp.ok(pg_temp.state(r) = '22023',
      '7k ⚠️ an `arInvoiceId` key on the AP path is refused -- no direction parameter exists');
  end;
end $$;

-- ============================================================================
-- SECTION 8 -- the balance is a PROJECTION, not a counter
--
-- ⚠️ THE POINT OF THIS SECTION. `paid = paid + x` and `paid = (select sum ...)`
--    agree on every test above. They differ only when the stored value is
--    already wrong -- and the whole reason to recompute is that nothing can
--    detect drift after the fact. So the stored value is corrupted on purpose
--    and the recompute is required to overwrite it from the rows.
-- ============================================================================
do $$
declare v record; v_inv uuid; v_paid numeric;
begin
  select ra.ar_invoice_id into v_inv from druthion_test.receipt_allocation ra
  group by ra.ar_invoice_id having count(*) > 1 limit 1;

  select coalesce(sum(allocated_txn_amount),0) into v_paid
  from druthion_test.receipt_allocation where ar_invoice_id = v_inv and status = 'ACTIVE';

  update druthion_test.ar_invoice set paid_txn_amount = 999999.0000,
                                      outstanding_txn_amount = -999999.0000
  where id = v_inv;
  perform druthion_test.fn_mfin_recompute_ar_invoice_settlement(v_inv);

  select paid_txn_amount, outstanding_txn_amount, total_txn_amount into v
  from druthion_test.ar_invoice where id = v_inv;
  perform pg_temp.ok(v.paid_txn_amount = v_paid,
    '8a a corrupted paid_txn_amount is OVERWRITTEN from the allocation rows, not incremented');
  perform pg_temp.ok(v.outstanding_txn_amount = v.total_txn_amount - v_paid,
    '8b outstanding is re-derived as total - paid');

  -- 8c a non-ACTIVE allocation is excluded from the sum, which is the hook a
  --    future reversal will use -- proven now so the projection is known to be
  --    status-aware before anything depends on it.
  update druthion_test.receipt_allocation set status = 'INACTIVE'
  where id = (select id from druthion_test.receipt_allocation where ar_invoice_id = v_inv order by created_at limit 1);
  perform druthion_test.fn_mfin_recompute_ar_invoice_settlement(v_inv);
  select paid_txn_amount into v from druthion_test.ar_invoice where id = v_inv;
  perform pg_temp.ok(v.paid_txn_amount < v_paid,
    '8c a non-ACTIVE allocation drops out of the projection');

  -- 8d the invariant guard itself
  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice where paid_txn_amount > total_txn_amount) = 0
    and (select count(*) from druthion_test.ap_invoice where paid_txn_amount > total_txn_amount) = 0,
    '8d no invoice anywhere is over-allocated after the whole suite');
  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice where outstanding_txn_amount < 0) = 0
    and (select count(*) from druthion_test.ap_invoice where outstanding_txn_amount < 0) = 0,
    '8e no invoice anywhere has negative outstanding');
end $$;

-- ============================================================================
-- Tally. INSIDE the transaction, before the ROLLBACK.
-- ============================================================================
do $$
declare v_total int; v_failed int; v_expected constant int := 135; r record;
begin
  select count(*), count(*) filter (where not pass) into v_total, v_failed from pg_temp.t_result;

  raise notice '';
  raise notice '════ %/% checks passed ════', v_total - v_failed, v_total;

  if v_failed > 0 then
    for r in select label from pg_temp.t_result where not pass order by seq loop
      raise warning 'FAILED: %', r.label;
    end loop;
    raise exception 'SETTLEMENT WRITE CONTRACT SUITE FAILED: % of % check(s) failed.', v_failed, v_total;
  end if;

  if v_total <> v_expected then
    raise exception 'SUITE INCOMPLETE: % check(s) ran, % expected. A check was lost, skipped, or added without updating this count.',
      v_total, v_expected;
  end if;

  raise notice 'Settlement write contract behaviour suite green (% checks).', v_total;
end $$;

rollback;

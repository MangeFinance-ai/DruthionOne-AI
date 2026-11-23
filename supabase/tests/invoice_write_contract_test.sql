-- Behaviour suite for 20260914100000_mfin_invoice_write_contract.sql
--
-- Run AFTER the fixture and AFTER the migration. Everything that needs real
-- committed state on both sides of an apply -- the lockdown, concurrency,
-- gaplessness, the rollback and the counterfactual -- lives in
-- invoice_write_contract_verify.sh instead.
--
-- Every test runs as `authenticated` with a real auth.uid(), because the whole
-- authorization chain hangs off auth.uid() and testing as the owner would prove
-- nothing.

\set ON_ERROR_STOP on

-- ⚠️ A suite whose only signal is a NOTICE is a suite that passes when it is
--    broken: psql's exit status ignores notices, so a harness grepping for
--    "FAIL" can be defeated by a check that never ran at all. Every result is
--    therefore TALLIED, the closing block RAISES on any failure, and it also
--    asserts the expected number of checks -- so a check deleted, skipped, or
--    lost to an early `return` is itself a failure.
drop table if exists pg_temp.t_result;
create temporary table pg_temp.t_result (seq serial, pass boolean, label text);

create or replace function pg_temp.ok(p_pass boolean, p_label text) returns void
language plpgsql as $$
begin
  insert into pg_temp.t_result (pass, label) values (coalesce(p_pass, false), p_label);
  raise notice '%', case when coalesce(p_pass, false) then 'PASS ' else 'FAIL ' end || p_label;
end $$;

-- Runs a statement as a user and returns 'OK' or 'RAISED: <message>'.
create or replace function pg_temp.attempt(p_uid text, p_sql text) returns text
language plpgsql as $$
begin
  perform set_config('role', 'authenticated', true);
  perform set_config('test.auth_uid', p_uid, true);
  execute p_sql;
  perform set_config('role', 'none', true);
  return 'OK';
exception when others then
  perform set_config('role', 'none', true);
  return 'RAISED: ' || sqlerrm;
end $$;

-- ⚠️ This suite is NOT re-runnable against state it already mutated. It creates
--    a fixed vendor invoice number that the AP unique index will reject the
--    second time, and the sequence-numbering checks assume a sequence nobody has
--    consumed. Run the fixture first, every time.
--
--    Without this guard the second run fails deep inside fn_mfin_create_ap_invoice
--    with a unique-violation, which reads exactly like the contract being broken
--    rather than the harness being misused. Name the real cause instead.
do $$
declare v_n bigint;
begin
  select (select count(*) from druthion_test.ar_invoice)
       + (select count(*) from druthion_test.ap_invoice) into v_n;
  if v_n > 0 then
    raise exception 'This suite needs a fresh fixture: % invoice(s) already exist. Re-run invoice_write_contract_fixture.sql (and the migration) first.', v_n;
  end if;
end $$;

-- Alpha's master data, and Beta's, as literals the tests can mix.
create or replace function pg_temp.ar_header(p_org int, p_over jsonb default '{}'::jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_object(
    'legalEntityId',      '00000000-0000-4000-8000-00000000000' || p_org,
    'customerId',         '00000000-0000-4000-8000-00000000009' || p_org,
    'accountingBookId',   '00000000-0000-4000-8000-00000000004' || p_org,
    'accountingPeriodId', '00000000-0000-4000-8000-00000000003' || p_org,
    'paymentTermId',      '00000000-0000-4000-8000-00000000005' || p_org,
    'invoiceDate', '2026-01-15', 'dueDate', '2026-02-14') || p_over;
$$;

create or replace function pg_temp.ar_line(p_org int, p_over jsonb default '{}'::jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_array(jsonb_build_object(
    'description','Work','quantity',2,'unitPrice',100,'taxAmount',10,
    'projectId',         '00000000-0000-4000-8000-00000000006' || p_org,
    'revenueAccountId',  '00000000-0000-4000-8000-00000000008' || p_org) || p_over);
$$;

create or replace function pg_temp.ap_header(p_org int, p_over jsonb default '{}'::jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_object(
    'legalEntityId',      '00000000-0000-4000-8000-00000000000' || p_org,
    'vendorId',           '00000000-0000-4000-8000-0000000000a' || p_org,
    'accountingBookId',   '00000000-0000-4000-8000-00000000004' || p_org,
    'accountingPeriodId', '00000000-0000-4000-8000-00000000003' || p_org,
    'paymentTermId',      '00000000-0000-4000-8000-00000000005' || p_org,
    'vendorInvoiceNumber','V-001',
    'invoiceDate', '2026-01-15', 'dueDate', '2026-02-14') || p_over;
$$;

create or replace function pg_temp.ap_line(p_org int, p_over jsonb default '{}'::jsonb) returns jsonb
language sql immutable as $$
  select jsonb_build_array(jsonb_build_object(
    'description','Supplies','quantity',3,'unitPrice',50,'taxAmount',5,
    'projectId',                '00000000-0000-4000-8000-00000000006' || p_org,
    'expenseOrAssetAccountId',  '00000000-0000-4000-8000-00000000008' || p_org) || p_over);
$$;

do $$
declare
  ALICE  constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';  -- Alpha, full
  BOB    constant text := 'bbbbbbbb-0000-4000-8000-00000000000b';  -- Beta,  full
  READER constant text := 'cccccccc-0000-4000-8000-00000000000c';  -- Alpha, READ only
  r text; v_id uuid; v_n int; v_txt text; v_num numeric; v_before int; v_after int;
  -- ⚠️ Section 14 re-reads the FIRST AR and AP invoices, long after v_id has
  --    been reassigned a dozen times. Held in their own locals so the audit
  --    checks name the invoices they mean rather than whatever came last.
  v_id_ar1 uuid; v_id_ap1 uuid;
begin
  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 1. AR create: the happy path ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', ALICE, true);
  v_id := druthion_test.fn_mfin_create_ar_invoice(
    pg_temp.ar_header(1),
    jsonb_build_array(
      jsonb_build_object('description','Consulting','quantity',10,'unitPrice',150.005,'taxAmount',30,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081'),
      jsonb_build_object('description','Retainer','quantity',1,'unitPrice',500,'taxAmount',0,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081')));
  perform set_config('role','none',true);
  v_id_ar1 := v_id;

  perform pg_temp.ok((select invoice_number from druthion_test.ar_invoice where id=v_id) like 'INV-2026-%',
    '1  number generated from document_sequence with the YEARLY year component');
  perform pg_temp.ok((select status_code from druthion_test.ar_invoice where id=v_id) = 'DRAFT',
    '1b status_code = DRAFT, server-owned');
  perform pg_temp.ok((select status from druthion_test.ar_invoice where id=v_id) = 'ACTIVE',
    '1c status = ACTIVE');
  perform pg_temp.ok((select created_by from druthion_test.ar_invoice where id=v_id)::text = ALICE
                 and (select updated_by from druthion_test.ar_invoice where id=v_id)::text = ALICE,
    '1d created_by / updated_by = auth.uid()');
  perform pg_temp.ok((select organization_id from druthion_test.ar_invoice where id=v_id) = 1,
    '1e organization taken from the session, not the payload');
  perform pg_temp.ok((select transaction_currency_code from druthion_test.ar_invoice where id=v_id) = 'USD'
                 and (select functional_currency_code from druthion_test.ar_invoice where id=v_id) = 'USD'
                 and (select exchange_rate from druthion_test.ar_invoice where id=v_id) = 1
                 and (select exchange_rate_source from druthion_test.ar_invoice where id=v_id) = 'SAME_CURRENCY',
    '1f currency derived from the book; rate 1; source SAME_CURRENCY');

  -- ⚠️ 10 x 150.005 = 1500.05 once rounded to the column scale. The header must
  --    equal the sum of the STORED lines, not of unrounded arithmetic.
  perform pg_temp.ok(
    (select subtotal_txn_amount from druthion_test.ar_invoice where id=v_id) =
    (select sum(line_amount) from druthion_test.ar_invoice_line where ar_invoice_id=v_id),
    '2  subtotal = SUM of the STORED line amounts (rounding-safe)');
  perform pg_temp.ok((select total_txn_amount from druthion_test.ar_invoice where id=v_id) = 2030.05,
    '2b total = subtotal + tax');
  perform pg_temp.ok((select total_func_amount from druthion_test.ar_invoice where id=v_id)
                   = (select total_txn_amount from druthion_test.ar_invoice where id=v_id),
    '2c total_func = total_txn (same currency)');
  perform pg_temp.ok((select paid_txn_amount from druthion_test.ar_invoice where id=v_id) = 0
                 and (select outstanding_txn_amount from druthion_test.ar_invoice where id=v_id)
                   = (select total_txn_amount from druthion_test.ar_invoice where id=v_id),
    '2d paid = 0, outstanding = total');
  perform pg_temp.ok((select posted_journal_entry_id from druthion_test.ar_invoice where id=v_id) is null,
    '2e posted_journal_entry_id NULL on create');
  perform pg_temp.ok(
    (select array_agg(line_number order by line_number) from druthion_test.ar_invoice_line where ar_invoice_id=v_id)
      = array[1,2],
    '3  line_number assigned sequentially from 1');
  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice_line
      where ar_invoice_id=v_id and (tax_category_id is not null or tax_rate_id is not null)) = 0,
    '3b tax_category_id / tax_rate_id stored NULL -- no unverified rate claim');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 4. AP create: the happy path ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', ALICE, true);
  v_id := druthion_test.fn_mfin_create_ap_invoice(pg_temp.ap_header(1), pg_temp.ap_line(1));
  v_id_ap1 := v_id;
  perform set_config('role','none',true);

  perform pg_temp.ok((select vendor_invoice_number from druthion_test.ap_invoice where id=v_id) = 'V-001',
    '4  vendor_invoice_number stored as entered');
  -- NEVER reset: no year component.
  perform pg_temp.ok((select internal_document_number from druthion_test.ap_invoice where id=v_id) = 'BILL-00500',
    '4b internal_document_number generated, NEVER reset -> no year component');
  perform pg_temp.ok((select approval_status from druthion_test.ap_invoice where id=v_id) = 'NOT_REQUIRED'
                 and (select match_status from druthion_test.ap_invoice where id=v_id) = 'NOT_APPLICABLE',
    '4c approval_status / match_status sentinels');
  perform pg_temp.ok(
    (select count(*) from druthion_test.ap_invoice_line where ap_invoice_id=v_id and line_purpose is null) = 1,
    '4d line_purpose stored as an explicit NULL');
  perform pg_temp.ok((select total_txn_amount from druthion_test.ap_invoice where id=v_id) = 155.00,
    '4e AP totals derived (3 x 50 + 5)');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 5. Every tenant FK is checked. RLS is NOT running in there. ---';
  -- ══════════════════════════════════════════════════════════════════════════
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"customerId":"00000000-0000-4000-8000-000000000092"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%customer belongs to a different organization%',
    '5  Beta''s CUSTOMER refused');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"legalEntityId":"00000000-0000-4000-8000-000000000002"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%legal entity belongs to a different organization%',
    '5b Beta''s LEGAL ENTITY refused');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"accountingBookId":"00000000-0000-4000-8000-000000000042"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%accounting book belongs to a different organization%',
    '5c Beta''s ACCOUNTING BOOK refused');

  -- ⚠️ The PARENT-owned path: period -> fiscal year -> calendar -> organization.
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"accountingPeriodId":"00000000-0000-4000-8000-000000000032"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%accounting period belongs to a different organization%',
    '5d Beta''s ACCOUNTING PERIOD refused (parent-owned path)');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"paymentTermId":"00000000-0000-4000-8000-000000000052"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%payment term belongs to a different organization%',
    '5e Beta''s PAYMENT TERM refused');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1, '{"projectId":"00000000-0000-4000-8000-000000000062"}')));
  perform pg_temp.ok(r like 'RAISED:%project belongs to a different organization%',
    '5f Beta''s PROJECT on a line refused');

  -- ⚠️ The other parent-owned path: account -> chart of accounts -> organization.
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1, '{"revenueAccountId":"00000000-0000-4000-8000-000000000082"}')));
  perform pg_temp.ok(r like 'RAISED:%account belongs to a different organization%',
    '5g Beta''s ACCOUNT on a line refused (parent-owned path)');

  -- ⚠️ AND NOTHING WAS WRITTEN. A check that refuses AFTER inserting the header
  --    would still "refuse" while leaving an orphan behind.
  perform pg_temp.ok((select count(*) from druthion_test.ar_invoice where organization_id = 2) = 0,
    '6  no cross-tenant refusal left a row behind');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 7. Authority ---';
  -- ══════════════════════════════════════════════════════════════════════════
  r := pg_temp.attempt(READER, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%do not have permission%',
    '7  a READ-only user cannot create');

  r := pg_temp.attempt(BOB, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%different organization%',
    '7b Beta''s admin cannot create inside Alpha');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 8. The payload is a contract, not a suggestion ---';
  -- ══════════════════════════════════════════════════════════════════════════
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"totalTxnAmount":999}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%does not accept%totalTxnAmount%',
    '8  a client-sent TOTAL is refused, not ignored');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"createdBy":"aaaaaaaa-0000-4000-8000-00000000000a"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%does not accept%createdBy%',
    '8b a client-sent createdBy is refused');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1, '{"taxRateId":"00000000-0000-4000-8000-000000000061"}')));
  perform pg_temp.ok(r like 'RAISED:%does not accept%taxRateId%',
    '8c a client-sent taxRateId is refused -- tax is entered, not derived');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"invoiceNumber":"MINE-1"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%does not accept%invoiceNumber%',
    '8d the browser cannot supply an AR invoice number');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 9. Line and currency rules ---';
  -- ══════════════════════════════════════════════════════════════════════════
  select count(*) into v_before from druthion_test.ar_invoice;
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, ''[]''::jsonb)', pg_temp.ar_header(1)));
  perform pg_temp.ok(r like 'RAISED:%at least one line%', '9  zero lines refused');
  select count(*) into v_after from druthion_test.ar_invoice;
  perform pg_temp.ok(v_before = v_after, '9b …and no header was left behind');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1, '{"quantity":null}')));
  perform pg_temp.ok(r like 'RAISED:%needs a quantity%', '9c a line without a quantity is refused');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1, '{"transactionCurrencyCode":"EUR"}'), pg_temp.ar_line(1)));
  perform pg_temp.ok(r like 'RAISED:%Foreign-currency invoices are not supported%',
    '9d a foreign currency is refused, naming the book''s currency');

  -- A flat fee is quantity 1 -- no separate mode.
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ar_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ar_header(1), pg_temp.ar_line(1, '{"quantity":1,"unitPrice":5000}')));
  perform pg_temp.ok(r = 'OK', '9e a flat fee is quantity 1 and works');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 10. Uniqueness, including the AR/AP asymmetry ---';
  -- ══════════════════════════════════════════════════════════════════════════
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_create_ap_invoice(%L::jsonb, %L::jsonb)',
    pg_temp.ap_header(1, '{"vendorInvoiceNumber":"V-001"}'), pg_temp.ap_line(1)));
  perform pg_temp.ok(r like 'RAISED:%ap_invoice_entity_vendor_number_uq%',
    '10  the SAME vendor''s number twice is refused by the unique index');

  -- ⚠️ THE ASYMMETRY. A vendor number is THEIRS, so two different vendors may
  --    each legitimately send "V-001". An organization-wide constraint would
  --    reject correct data.
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', BOB, true);
  v_id := druthion_test.fn_mfin_create_ap_invoice(
    pg_temp.ap_header(2, '{"vendorInvoiceNumber":"V-001"}'), pg_temp.ap_line(2));
  perform set_config('role','none',true);
  perform pg_temp.ok(v_id is not null,
    '10b a DIFFERENT vendor may use the same number -- the AR/AP asymmetry holds');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 11. Update ---';
  -- ══════════════════════════════════════════════════════════════════════════
  select id into v_id from druthion_test.ar_invoice where organization_id = 1 order by invoice_number limit 1;

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_update_ar_invoice(%L::uuid, ''{"dueDate":"2026-03-31"}''::jsonb)', v_id));
  perform pg_temp.ok(r = 'OK' and (select due_date from druthion_test.ar_invoice where id=v_id) = date '2026-03-31',
    '11  dueDate updates');
  perform pg_temp.ok((select updated_by from druthion_test.ar_invoice where id=v_id)::text = ALICE,
    '11b updated_by = auth.uid()');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_update_ar_invoice(%L::uuid, ''{"totalTxnAmount":1}''::jsonb)', v_id));
  perform pg_temp.ok(r like 'RAISED:%does not accept%', '11c a total cannot be patched');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_update_ar_invoice(%L::uuid, ''{"statusCode":"SENT"}''::jsonb)', v_id));
  perform pg_temp.ok(r like 'RAISED:%does not accept%statusCode%',
    '11d statusCode cannot be patched -- transitions are blocked');

  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_update_ar_invoice(%L::uuid, ''{"paymentTermId":"00000000-0000-4000-8000-000000000052"}''::jsonb)', v_id));
  perform pg_temp.ok(r like 'RAISED:%different organization%', '11e a cross-tenant payment term is refused');

  r := pg_temp.attempt(BOB, format(
    'select druthion_test.fn_mfin_update_ar_invoice(%L::uuid, ''{"dueDate":"2026-04-30"}''::jsonb)', v_id));
  perform pg_temp.ok(r like 'RAISED:%do not have permission%',
    '11f Beta''s admin cannot update Alpha''s invoice');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 12. A posted invoice refuses updates ---';
  -- ══════════════════════════════════════════════════════════════════════════
  update druthion_test.ar_invoice set posted_journal_entry_id = 42 where id = v_id;
  r := pg_temp.attempt(ALICE, format(
    'select druthion_test.fn_mfin_update_ar_invoice(%L::uuid, ''{"dueDate":"2026-05-31"}''::jsonb)', v_id));
  perform pg_temp.ok(r like 'RAISED:%posted and can no longer be edited%',
    '12  a posted invoice refuses the update');
  perform pg_temp.ok((select due_date from druthion_test.ar_invoice where id=v_id) = date '2026-03-31',
    '12b …and nothing changed');
  update druthion_test.ar_invoice set posted_journal_entry_id = null where id = v_id;

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 12b. ⚠️ PRECISION. Four decimals must survive, end to end ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ THIS EXISTS BECAUSE THE SUITE ONCE PASSED 99/99 AGAINST THE WRONG SHAPE.
  --    The fixture declared numeric(18,2) while production is numeric(19,4), so
  --    every "green" was measured on columns two decimals narrower than the
  --    real ones. At (18,2) this exact input stored 301.00 and the 0.0001 tax
  --    VANISHED -- silently, with no error, which is how a money bug ships.
  --
  --    The contract itself never changed and never rounds explicitly: it
  --    assigns `quantity * unit_price` unrounded and lets the column's declared
  --    scale do the rounding. That is the mechanism this block proves, and it
  --    is why a literal round(x, 2) anywhere in this codebase would be a defect.
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', ALICE, true);
  v_id := druthion_test.fn_mfin_create_ar_invoice(
    pg_temp.ar_header(1, '{"dueDate":"2026-06-30"}'::jsonb),
    jsonb_build_array(
      jsonb_build_object('description','Precision','quantity',3,'unitPrice',100.3333,'taxAmount',0.0001,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081')));
  perform set_config('role','none',true);

  perform pg_temp.ok(
    (select line_amount from druthion_test.ar_invoice_line where ar_invoice_id = v_id) = 300.9999,
    '12c 3 x 100.3333 stores 300.9999 -- not rounded to 301.00');
  perform pg_temp.ok(
    (select tax_amount from druthion_test.ar_invoice_line where ar_invoice_id = v_id) = 0.0001,
    '12d a tax of 0.0001 survives storage rather than vanishing');

  -- ⚠️ The invariant that holds at ANY column scale, and the one Stage 2B was
  --    designed around: the header is summed from the STORED lines, so it can
  --    never disagree with its own body however the columns are declared.
  perform pg_temp.ok(
    (select subtotal_txn_amount from druthion_test.ar_invoice where id = v_id)
      = (select coalesce(sum(line_amount), 0) from druthion_test.ar_invoice_line where ar_invoice_id = v_id)
    and (select tax_txn_amount from druthion_test.ar_invoice where id = v_id)
      = (select coalesce(sum(tax_amount), 0) from druthion_test.ar_invoice_line where ar_invoice_id = v_id),
    '12e header subtotal and tax equal the SUM of the stored line values');
  perform pg_temp.ok(
    (select total_txn_amount from druthion_test.ar_invoice where id = v_id) = 301.0000
    and (select outstanding_txn_amount from druthion_test.ar_invoice where id = v_id) = 301.0000,
    '12f total = 300.9999 + 0.0001 = 301.0000, and outstanding matches it');

  -- ⚠️ SIX-DECIMAL QUANTITY. The surface the old (18,4) fixture could not reach.
  --    quantity is numeric(19,6) live, so quantity * unit_price is a six-by-four
  --    multiplication whose exact product runs past the four decimals the column
  --    can hold: 3.333333 x 3.0000 = 9.999999 exactly, stored as 10.0000.
  --
  --    ⚠️ That rounding must happen ONCE, at assignment. The contract does not
  --       round explicitly, and adding a round(x, 4) "because quantity has six
  --       decimals" would round twice -- once in the expression and once on
  --       storage -- which can differ by a unit in the last place. This check
  --       pins the single-rounding behaviour, and 12i pins the consequence that
  --       matters: the header still equals the sum of what was STORED, not of
  --       the unrounded products.
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', ALICE, true);
  v_id := druthion_test.fn_mfin_create_ar_invoice(
    pg_temp.ar_header(1, '{"dueDate":"2026-07-31"}'::jsonb),
    jsonb_build_array(
      jsonb_build_object('description','Six-dp qty','quantity',3.333333,'unitPrice',3,'taxAmount',0,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081'),
      jsonb_build_object('description','Fractional','quantity',0.000001,'unitPrice',1000000,'taxAmount',0,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081')));
  perform set_config('role','none',true);

  perform pg_temp.ok(
    (select quantity from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id and description = 'Six-dp qty') = 3.333333,
    '12h a six-decimal quantity is stored at six decimals, not truncated to four');
  perform pg_temp.ok(
    (select line_amount from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id and description = 'Six-dp qty') = 10.0000,
    '12i 3.333333 x 3 = 9.999999 exactly, stored as 10.0000 -- rounded once, at assignment');
  perform pg_temp.ok(
    (select line_amount from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id and description = 'Fractional') = 1.0000,
    '12j 0.000001 x 1000000 = 1.0000 -- the six-decimal end of the range works too');
  perform pg_temp.ok(
    (select subtotal_txn_amount from druthion_test.ar_invoice where id = v_id)
      = (select coalesce(sum(line_amount), 0) from druthion_test.ar_invoice_line where ar_invoice_id = v_id)
    and (select subtotal_txn_amount from druthion_test.ar_invoice where id = v_id) = 11.0000,
    '12k header (11.0000) equals the sum of the stored lines');

  -- ⚠️ 12k ALONE DOES NOT PROVE "summed from STORED lines". Measured: for that
  --    invoice, sum-of-stored and round-of-unrounded-sum are BOTH 11.0000
  --    (10.0000 + 1.0000 vs 9.999999 + 1.000000 -> 11.0000). It is a consistency
  --    check, not a discriminating one, and labelling it as the latter would
  --    have been the test claiming more than it measures.
  --
  --    THIS is the discriminating case, and only a six-decimal quantity makes it
  --    constructible: three lines of 0.000005 x 10.0000 = 0.00005 each.
  --
  --      each line stored          0.00005 -> 0.0001   (rounded at assignment)
  --      SUM of stored lines       0.0001 x 3        = 0.0003   <- correct
  --      sum of unrounded, rounded 0.00015           = 0.0002   <- what a
  --                                                     re-implementation of
  --                                                     the same arithmetic in
  --                                                     the header would give
  --
  --    The two differ by a unit in the last place. A header computed from
  --    in-memory products instead of stored rows would read 0.0002 and disagree
  --    with its own body -- silently, and only on invoices nobody thinks to
  --    check. Both figures verified directly against PostgreSQL 16.
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', ALICE, true);
  v_id := druthion_test.fn_mfin_create_ar_invoice(
    pg_temp.ar_header(1, '{"dueDate":"2026-08-31"}'::jsonb),
    jsonb_build_array(
      jsonb_build_object('description','Tiny A','quantity',0.000005,'unitPrice',10,'taxAmount',0,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081'),
      jsonb_build_object('description','Tiny B','quantity',0.000005,'unitPrice',10,'taxAmount',0,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081'),
      jsonb_build_object('description','Tiny C','quantity',0.000005,'unitPrice',10,'taxAmount',0,
        'projectId','00000000-0000-4000-8000-000000000061','revenueAccountId','00000000-0000-4000-8000-000000000081')));
  perform set_config('role','none',true);

  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id and line_amount = 0.0001) = 3,
    '12l each 0.000005 x 10 line stores 0.0001 (0.00005 rounded up at assignment)');
  perform pg_temp.ok(
    (select subtotal_txn_amount from druthion_test.ar_invoice where id = v_id) = 0.0003,
    '12m ⚠️ header reads 0.0003 -- the SUM OF STORED LINES, not 0.0002');
  perform pg_temp.ok(
    (select subtotal_txn_amount from druthion_test.ar_invoice where id = v_id) <> 0.0002,
    '12n …and specifically NOT 0.0002, which re-deriving the header would give');

  -- ⚠️ The scale is asserted directly too. Without this, a future fixture that
  --    quietly narrowed a column would make 12c fail with no clue why.
  perform pg_temp.ok(
    (select count(*) from information_schema.columns
      where table_schema='druthion_test'
        and ((table_name='ar_invoice' and column_name in
                ('subtotal_txn_amount','tax_txn_amount','total_txn_amount','total_func_amount',
                 'paid_txn_amount','outstanding_txn_amount'))
          or (table_name='ar_invoice_line' and column_name in ('line_amount','tax_amount','unit_price')))
        and numeric_scale = 4) = 9,
    '12g every AR monetary column is declared with scale 4, as production has it');
  perform pg_temp.ok(
    (select numeric_scale from information_schema.columns
      where table_schema='druthion_test' and table_name='ar_invoice_line'
        and column_name='quantity') = 6,
    '12g2 …and quantity with scale 6, which is what makes 12h-12n meaningful');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 13. Shape ---';
  -- ══════════════════════════════════════════════════════════════════════════
  select count(*) into v_n from pg_proc p join pg_namespace n on n.oid=p.pronamespace
  where n.nspname='druthion_test'
    and p.proname in ('fn_mfin_create_ar_invoice','fn_mfin_create_ap_invoice',
                      'fn_mfin_update_ar_invoice','fn_mfin_update_ap_invoice')
    and p.prosecdef and array_to_string(p.proconfig,',') like '%search_path=druthion_test, pg_temp%';
  perform pg_temp.ok(v_n = 4, '13  all four RPCs are SECURITY DEFINER with a pinned search_path');

  perform pg_temp.ok(
    not has_function_privilege('authenticated','druthion_test.fn_mfin_assert_tenant_fk(bigint, text, uuid)','EXECUTE')
    and not has_function_privilege('authenticated','druthion_test.fn_mfin_issue_document_number(bigint, uuid, text, uuid)','EXECUTE'),
    '13b the internals are NOT client-executable (definer-nested only)');

  perform pg_temp.ok(
    (select count(*) from pg_policies where schemaname='druthion_test'
      and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')) = 12,
    '13c Stage 2A''s 12 policies untouched');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 14. audit stamping on server-created rows (20260919100000) ---';
  -- ══════════════════════════════════════════════════════════════════════════
  --
  -- ⚠️ THE LIVE DEFECT THESE EXIST FOR:
  --
  --        null value in column "created_by" of relation "ar_invoice_line"
  --
  -- The header insert stamped all four audit columns. The line insert, in the
  -- same function, stamped none. Every check above this one passed anyway,
  -- because the fixture declared the line tables WITHOUT audit columns -- so
  -- this section is only able to fail at all because the fixture was corrected
  -- in the same change.
  --
  -- ⚠️ THE ASSERTIONS ARE ON THE VALUE, NEVER ON `IS NOT NULL`. A NOT NULL
  --    check passes for a row stamped with the definer, the table owner, or any
  --    other identity that is not the person who raised the invoice -- which is
  --    the failure that matters once the 23502 is gone.

  -- The AR invoice created in section 1 has TWO lines. Alice raised it.
  perform pg_temp.ok(
    (select created_by from druthion_test.ar_invoice where id = v_id_ar1)::text = ALICE,
    '14  AR header created_by = auth.uid()');
  perform pg_temp.ok(
    (select updated_by from druthion_test.ar_invoice where id = v_id_ar1)::text = ALICE,
    '14b AR header updated_by = auth.uid()');

  -- ⚠️ COUNTED, NOT SAMPLED. `(select created_by from … limit 1)` passes when
  --    the first line is stamped and the second is not, which is exactly what a
  --    loop that stamps only before the first iteration would produce.
  select count(*) into v_n from druthion_test.ar_invoice_line where ar_invoice_id = v_id_ar1;
  perform pg_temp.ok(v_n = 2, '14c the AR invoice really has two lines to check');

  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id_ar1 and created_by::text = ALICE) = v_n,
    '14d EVERY AR line created_by = auth.uid()');
  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id_ar1 and updated_by::text = ALICE) = v_n,
    '14e EVERY AR line updated_by = auth.uid()');
  perform pg_temp.ok(
    (select count(*) from druthion_test.ar_invoice_line
      where ar_invoice_id = v_id_ar1 and created_at is not null and updated_at is not null) = v_n,
    '14f EVERY AR line carries created_at and updated_at');

  -- ⚠️ THE LINE ACTOR EQUALS THE HEADER ACTOR, not merely "some uuid". Header
  --    and lines are written in one statement by one person; two different
  --    actors on one invoice would be a false statement about a financial
  --    record, and it is what three separate identity lookups invite.
  perform pg_temp.ok(
    not exists (select 1 from druthion_test.ar_invoice_line l
                join druthion_test.ar_invoice i on i.id = l.ar_invoice_id
                where l.ar_invoice_id = v_id_ar1
                  and (l.created_by is distinct from i.created_by
                    or l.updated_by is distinct from i.updated_by)),
    '14g every AR line''s actor is the SAME actor as its header''s');

  -- The AP twin, created in section 5 by Alice.
  select count(*) into v_n from druthion_test.ap_invoice_line where ap_invoice_id = v_id_ap1;
  perform pg_temp.ok(
    v_n > 0
    and (select count(*) from druthion_test.ap_invoice_line
          where ap_invoice_id = v_id_ap1
            and created_by::text = ALICE and updated_by::text = ALICE
            and created_at is not null and updated_at is not null) = v_n
    and (select created_by from druthion_test.ap_invoice where id = v_id_ap1)::text = ALICE
    and (select updated_by from druthion_test.ap_invoice where id = v_id_ap1)::text = ALICE,
    '14h the AP twin stamps header and every line identically');

  -- ⚠️ A DIFFERENT CALLER IS RECORDED AS A DIFFERENT ACTOR. Both preceding
  --    invoices were Alice's, so a function that hard-coded her uuid -- or that
  --    recorded the DEFINER, which is constant for every caller -- would satisfy
  --    every check above. Bob raising his own invoice is what separates
  --    "the actor is stamped" from "a uuid is stamped".
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', BOB, true);
  v_id := druthion_test.fn_mfin_create_ar_invoice(pg_temp.ar_header(2), pg_temp.ar_line(2));
  perform set_config('role','none',true);

  perform pg_temp.ok(
    (select created_by from druthion_test.ar_invoice where id = v_id)::text = BOB
    and (select count(*) from druthion_test.ar_invoice_line
          where ar_invoice_id = v_id and created_by::text = BOB and updated_by::text = BOB) =
        (select count(*) from druthion_test.ar_invoice_line where ar_invoice_id = v_id),
    '14i a different caller is recorded as a different actor, on header and lines');

  -- ⚠️ THE CLIENT CANNOT NAME THE ACTOR. fn_mfin_assert_payload_keys REFUSES an
  --    unknown key rather than ignoring it, so this is rejected before anything
  --    is written -- the payload never reaches an insert. A contract that
  --    merely IGNORED the key would leave the door open for a later edit to
  --    start reading it.
  r := pg_temp.attempt(ALICE, $q$select druthion_test.fn_mfin_create_ar_invoice(
         pg_temp.ar_header(1, '{"createdBy":"dddddddd-0000-4000-8000-00000000000d"}'::jsonb),
         pg_temp.ar_line(1))$q$);
  perform pg_temp.ok(r like 'RAISED:%', '14j a client-supplied createdBy is REFUSED, not ignored');

  r := pg_temp.attempt(ALICE, $q$select druthion_test.fn_mfin_create_ar_invoice(
         pg_temp.ar_header(1),
         pg_temp.ar_line(1, '{"createdBy":"dddddddd-0000-4000-8000-00000000000d"}'::jsonb))$q$);
  perform pg_temp.ok(r like 'RAISED:%', '14k a client-supplied createdBy on a LINE is REFUSED too');

  perform pg_temp.ok(
    not exists (select 1 from druthion_test.ar_invoice_line
                 where created_by::text = 'dddddddd-0000-4000-8000-00000000000d'
                    or updated_by::text = 'dddddddd-0000-4000-8000-00000000000d')
    and not exists (select 1 from druthion_test.ar_invoice
                 where created_by::text = 'dddddddd-0000-4000-8000-00000000000d'),
    '14l …and no spoofed actor reached any row');

  -- ⚠️ NO AUTHENTICATED ACTOR => NOTHING IS WRITTEN. The guard is the first
  --    thing the function does, before the number is issued and before any row
  --    exists, and it is asserted here rather than assumed from reading it.
  select count(*) into v_before from druthion_test.ar_invoice;
  r := pg_temp.attempt('', $q$select druthion_test.fn_mfin_create_ar_invoice(
         pg_temp.ar_header(1), pg_temp.ar_line(1))$q$);
  select count(*) into v_after from druthion_test.ar_invoice;
  perform pg_temp.ok(r like 'RAISED:%Not authenticated%' and v_after = v_before,
    '14m an unauthenticated caller is refused and writes no financial row');
end $$;

-- ============================================================================
-- Tally. ⚠️ This block must RAISE if anything failed -- and it must also refuse
-- a run that produced the wrong NUMBER of checks, because a suite that quietly
-- stopped halfway would otherwise report a clean sweep of whatever it reached.
-- ============================================================================
do $$
declare v_total int; v_failed int; v_expected constant int := 76; r record;
begin
  select count(*), count(*) filter (where not pass) into v_total, v_failed from pg_temp.t_result;

  raise notice '';
  raise notice '════ %/% checks passed ════', v_total - v_failed, v_total;

  if v_failed > 0 then
    for r in select label from pg_temp.t_result where not pass order by seq loop
      raise warning 'FAILED: %', r.label;
    end loop;
    raise exception 'BEHAVIOUR SUITE FAILED: % of % check(s) failed.', v_failed, v_total;
  end if;

  if v_total <> v_expected then
    raise exception 'BEHAVIOUR SUITE INCOMPLETE: % check(s) ran, % expected. A check was lost, skipped, or added without updating this count.',
      v_total, v_expected;
  end if;

  raise notice 'Stage 2B behaviour suite green (% checks).', v_total;
end $$;

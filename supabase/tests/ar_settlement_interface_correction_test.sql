-- Behaviour suite for 20260915100000_mfin_ar_settlement_interface_correction.
--
-- ============================================================================
-- WHAT THIS PROVES
-- ============================================================================
-- After the correction, the entitlement that opens `receipt` and
-- `receipt_allocation` is `MFIN_MI_PAYMENT`, and holding `MFIN_MI_RECEIPT`
-- opens neither. Both halves are asserted, because only the second one is a
-- security property: a correction that ADDED the new code beside the old would
-- satisfy every positive test in this file and still leave the wrong page
-- reading customer money.
--
--   receipt (table)  = customer money RECEIVED (it carries customer_id)
--   MFIN_MI_PAYMENT  = "Record payments received from customers."   <- owns it
--   MFIN_MI_RECEIPT  = "Receipts issued to customers."  a DOCUMENT, no table
--
-- Run AFTER the fixture, AFTER Stage 2A, AFTER the lockdown, AFTER the
-- correction. The counterfactual, the rollback and the idempotency cycle need
-- committed state on both sides of an apply and live in
-- ar_settlement_interface_correction_verify.sh.
--
-- ⚠️ Every probe signs in as a real user. A test that forgets `set role` runs as
--    the table owner, who bypasses RLS entirely, and would pass against a
--    completely open database. `assert_not_owner` refuses to run if the role did
--    not change.
--
-- ── The users this file uses, all from the Stage 2A fixture ────────────────
--     mipay     Tenant A, MFIN_MI_PAYMENT only   <- the POSITIVE case now
--     receiver  Tenant A, MFIN_MI_RECEIPT only   <- the NEGATIVE case now
--     payer     Tenant A, MFIN_MO_PAYMENT only   <- AP regression
--     morec     Tenant A, MFIN_MO_RECEIPT only   <- still maps to nothing
--     alice     Tenant A, everything
--     bob       Tenant B, everything             <- the leak probe
--     dave      Tenant A, no grants
--
-- Changes nothing: ends in ROLLBACK.

\set ON_ERROR_STOP on

-- ⚠️ Tallied, not merely printed. A suite whose only signal is NOTICE passes
--    when it is broken -- psql's exit status ignores notices. Every result is
--    recorded, the closing block RAISES on any failure, and it asserts the
--    expected COUNT so a check lost to an early return is itself a failure.
drop table if exists pg_temp.t_result;
create temporary table pg_temp.t_result (seq serial, pass boolean, label text);

-- ⚠️ DROPS BACK TO THE SESSION ROLE TO RECORD, THEN RESTORES IT.
--
--    Every probe below runs as `authenticated`, and `authenticated` has no
--    privilege on a temporary table — so recording a result while signed in
--    raises "permission denied for table t_result" and the suite dies on its
--    second check. Measured, not theorised: that is exactly how this file first
--    failed. Saving and restoring the role keeps each probe's sign-in intact
--    across the recording, which matters because the probes are grouped by user.
create or replace function pg_temp.ok(p_pass boolean, p_label text) returns void
language plpgsql as $$
declare v_role text := current_setting('role');
begin
  perform set_config('role', 'none', true);
  insert into pg_temp.t_result (pass, label) values (coalesce(p_pass, false), p_label);
  raise notice '%', case when coalesce(p_pass, false) then 'PASS ' else 'FAIL ' end || p_label;
  perform set_config('role', v_role, true);
end $$;

create or replace function pg_temp.sign_in(p_uid text) returns void language plpgsql as $$
begin
  execute 'set local role authenticated';
  execute format('set local test.auth_uid = %L', p_uid);
end $$;

create or replace function pg_temp.sign_out() returns void language plpgsql as $$
begin reset role; set local test.auth_uid = ''; end $$;

create or replace function pg_temp.assert_not_owner() returns void language plpgsql as $$
begin
  if current_user = session_user then
    raise exception 'FAIL: still running as the table owner, who bypasses RLS. Every test below would pass against an open database.';
  end if;
end $$;

create or replace function pg_temp.visible(p_table text) returns int language plpgsql as $$
declare v int; begin
  execute format('select count(*) from druthion_test.%I', p_table) into v; return v;
end $$;

-- Runs one statement as `authenticated` with a given auth.uid() and returns the
-- SQLSTATE it raised, or 'NO-ERROR'.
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

begin;

do $$
declare
  MIPAY    constant text := '33333333-0000-4000-8000-000000000003';  -- MFIN_MI_PAYMENT only
  RECEIVER constant text := '22222222-0000-4000-8000-000000000002';  -- MFIN_MI_RECEIPT only
  PAYER    constant text := '11111111-0000-4000-8000-000000000001';  -- MFIN_MO_PAYMENT only
  MOREC    constant text := '44444444-0000-4000-8000-000000000004';  -- MFIN_MO_RECEIPT only
  ALICE    constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';  -- tenant A, everything
  BOB      constant text := 'bbbbbbbb-0000-4000-8000-00000000000b';  -- tenant B, everything
  DAVE     constant text := 'dddddddd-0000-4000-8000-00000000000d';  -- tenant A, nothing
  v_count int;
  a_rec uuid; b_rec uuid; a_inv uuid; b_alloc uuid; v_cross uuid;
begin
  select id into a_rec from druthion_test.receipt where organization_id = 1 limit 1;
  select id into b_rec from druthion_test.receipt where organization_id = 2 limit 1;
  select id into a_inv from druthion_test.ar_invoice where organization_id = 1 limit 1;
  select ra.id into b_alloc from druthion_test.receipt_allocation ra
    join druthion_test.receipt r on r.id = ra.receipt_id where r.organization_id = 2 limit 1;

  perform pg_temp.ok(a_rec is not null and b_rec is not null and a_inv is not null and b_alloc is not null,
    '0  fixture supplies a receipt and an allocation in each tenant');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 1. POSITIVE: MFIN_MI_PAYMENT now owns customer money received ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- Before the correction this user saw nothing: Stage 2A's test 6 asserted
  -- exactly that, on the belief that MFIN_MI_PAYMENT mapped to no table. The
  -- registry says otherwise, and this is the inversion.
  perform pg_temp.sign_in(MIPAY);
  perform pg_temp.assert_not_owner();

  perform pg_temp.ok(pg_temp.visible('receipt') = 1,
    '1a MFIN_MI_PAYMENT reads its own tenant''s receipt');
  perform pg_temp.ok(pg_temp.visible('receipt_allocation') = 1,
    '1b …and its receipt allocation');

  select count(*) into v_count from druthion_test.receipt where id = b_rec;
  perform pg_temp.ok(v_count = 0,
    '1c TENANT ISOLATION: it does NOT read Tenant B''s receipt, by id');
  select count(*) into v_count from druthion_test.receipt where organization_id = 2;
  perform pg_temp.ok(v_count = 0,
    '1d …nor by filter');
  select count(*) into v_count from druthion_test.receipt_allocation where id = b_alloc;
  perform pg_temp.ok(v_count = 0,
    '1e …nor Tenant B''s receipt allocation');

  -- ⚠️ Money In must not have become Money Out. The correction moves a code
  --    WITHIN Money In; if it had been ORed with an MO code this is what fails.
  perform pg_temp.ok(pg_temp.visible('payment') = 0,
    '1f DIRECTION: MFIN_MI_PAYMENT still opens no payment');
  perform pg_temp.ok(pg_temp.visible('payment_allocation') = 0,
    '1g …and no payment allocation');
  perform pg_temp.ok(pg_temp.visible('ar_invoice') = 0,
    '1h …and no AR invoice — the grant is for settlement, not for invoices');

  perform pg_temp.sign_out();

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 2. ⚠️ NEGATIVE: MFIN_MI_RECEIPT must no longer open these tables ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- THE MANDATORY HALF. "Receipts issued to customers" is a document interface.
  -- Holding it must not reach customer money received merely because the table
  -- is spelled `receipt`. A correction that ADDED MFIN_MI_PAYMENT beside the old
  -- code would pass section 1 and fail here, which is the point.
  perform pg_temp.sign_in(RECEIVER);
  perform pg_temp.assert_not_owner();

  v_count := pg_temp.visible('receipt');
  perform pg_temp.ok(v_count = 0,
    '2a MFIN_MI_RECEIPT alone reads NO receipt');
  perform pg_temp.ok(pg_temp.visible('receipt_allocation') = 0,
    '2b …and NO receipt allocation');
  select count(*) into v_count from druthion_test.receipt where id = a_rec;
  perform pg_temp.ok(v_count = 0,
    '2c …not even its own tenant''s, by id');
  perform pg_temp.ok(pg_temp.visible('payment') = 0,
    '2d …and no payment either');

  perform pg_temp.sign_out();

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 3. AP REGRESSION: Money Out authorization is untouched ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(PAYER);
  perform pg_temp.ok(pg_temp.visible('payment') = 1,
    '3a MFIN_MO_PAYMENT still reads its own tenant''s payment');
  perform pg_temp.ok(pg_temp.visible('payment_allocation') = 1,
    '3b …and its payment allocation');
  perform pg_temp.ok(pg_temp.visible('receipt') = 0,
    '3c …and still opens no receipt');
  perform pg_temp.sign_out();

  perform pg_temp.sign_in(MOREC);
  perform pg_temp.ok(pg_temp.visible('receipt') = 0,
    '3d MFIN_MO_RECEIPT still maps to nothing — no receipt');
  perform pg_temp.ok(pg_temp.visible('payment') = 0,
    '3e …and no payment');
  perform pg_temp.sign_out();

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 4. Full access and no access are both unchanged ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  perform pg_temp.ok(pg_temp.visible('receipt') = 1,
    '4a a full-access user still reads their tenant''s receipt');
  perform pg_temp.ok(pg_temp.visible('receipt_allocation') = 1,
    '4b …and its allocation');
  perform pg_temp.sign_out();

  perform pg_temp.sign_in(BOB);
  perform pg_temp.ok(pg_temp.visible('receipt') = 1,
    '4c Tenant B''s full-access user reads exactly one receipt — their own');
  select count(*) into v_count from druthion_test.receipt where id = a_rec;
  perform pg_temp.ok(v_count = 0,
    '4d …and not Tenant A''s');
  perform pg_temp.sign_out();

  perform pg_temp.sign_in(DAVE);
  perform pg_temp.ok(pg_temp.visible('receipt') = 0,
    '4e a user with no grants reads no receipt');
  perform pg_temp.sign_out();

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 5. The dual resolver still hides a cross-tenant allocation ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ Created as the OWNER, because the INSERT policy correctly refuses it and
  --    the grant is revoked besides. The question is not whether it can be made;
  --    it is who can SEE it once it exists. Stage 2A's answer was "neither
  --    tenant", and moving the interface code must not have changed that.
  insert into druthion_test.receipt_allocation
    (receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount)
  select b_rec, a_inv, 1.0000, 1.0000
  returning id into v_cross;

  perform pg_temp.sign_in(MIPAY);
  select count(*) into v_count from druthion_test.receipt_allocation where id = v_cross;
  perform pg_temp.ok(v_count = 0,
    '5a a receipt/invoice pair from different tenants is invisible to Tenant A');
  perform pg_temp.sign_out();

  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.receipt_allocation where id = v_cross;
  perform pg_temp.ok(v_count = 0,
    '5b …and to Tenant B — invisible to BOTH, not visible to either');
  perform pg_temp.sign_out();

  -- Not deleted here: the whole file ends in ROLLBACK, which is what removes it.

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 6. ⚠️ The settlement write path is still shut ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- The correction must not have reopened what 20260915090000 closed. 42501 is
  -- insufficient_privilege: refused by a missing GRANT, loudly. A refusal by a
  -- missing POLICY would instead affect zero rows silently, which a client reads
  -- as success — that distinction is why the SQLSTATE is the assertion.
  perform pg_temp.ok(
    pg_temp.sqlstate_of(MIPAY, format(
      'insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount)
       values (%L, %L, 1.0000, 1.0000)', a_rec, a_inv)) = '42501',
    '6a MFIN_MI_PAYMENT cannot direct-INSERT a receipt allocation -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(MIPAY,
      'update druthion_test.receipt_allocation set allocated_txn_amount = 999') = '42501',
    '6b …nor direct-UPDATE one -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(MIPAY,
      'insert into druthion_test.receipt (organization_id, legal_entity_id, receipt_number)
       values (1, ''00000000-0000-4000-8000-000000000001''::uuid, ''RC-X'')') = '42501',
    '6c …nor INSERT a receipt -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(MIPAY, 'update druthion_test.receipt set transaction_amount = 999') = '42501',
    '6d …nor UPDATE one -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(ALICE, 'delete from druthion_test.receipt_allocation') = '42501',
    '6e DELETE is still revoked for everyone -> 42501');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 7. Policy shape ---';
  -- ══════════════════════════════════════════════════════════════════════════
  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';
  perform pg_temp.ok(v_count = 6, '7a exactly 6 receipt policies name MFIN_MI_PAYMENT');

  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';
  perform pg_temp.ok(v_count = 0, '7b ⚠️ and NOT ONE still names MFIN_MI_RECEIPT — replaced, not ORed');

  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test' and tablename in ('payment','payment_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_PAYMENT%';
  perform pg_temp.ok(v_count = 6, '7c AP''s 6 policies still name MFIN_MO_PAYMENT');

  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_%'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_%';
  perform pg_temp.ok(v_count = 0, '7d no policy mixes a Money In and a Money Out code');

  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test'
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
  perform pg_temp.ok(v_count = 24, '7e all 24 Stage 2A policies still present — six replaced, none lost');

  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test' and tablename in ('receipt','receipt_allocation')
    and (btrim(coalesce(qual,'')) = 'true' or btrim(coalesce(with_check,'')) = 'true'
         or cmd in ('DELETE','ALL'));
  perform pg_temp.ok(v_count = 0, '7f no unconditional, DELETE or FOR ALL policy appeared');
end $$;

-- ============================================================================
-- Tally.
--
-- ⚠️ INSIDE the transaction, before the ROLLBACK. `t_result` is filled by the
--    block above, so rolling back first would discard every result and the
--    tally would read zero checks — which its own count assertion would catch,
--    but as the wrong failure.
-- ============================================================================
do $$
declare v_total int; v_failed int; v_expected constant int := 36; r record;
begin
  select count(*), count(*) filter (where not pass) into v_total, v_failed from pg_temp.t_result;

  raise notice '';
  raise notice '════ %/% checks passed ════', v_total - v_failed, v_total;

  if v_failed > 0 then
    for r in select label from pg_temp.t_result where not pass order by seq loop
      raise warning 'FAILED: %', r.label;
    end loop;
    raise exception 'AR SETTLEMENT INTERFACE CORRECTION SUITE FAILED: % of % check(s) failed.', v_failed, v_total;
  end if;

  if v_total <> v_expected then
    raise exception 'SUITE INCOMPLETE: % check(s) ran, % expected. A check was lost, skipped, or added without updating this count.',
      v_total, v_expected;
  end if;

  raise notice 'AR settlement interface correction behaviour suite green (% checks).', v_total;
end $$;

rollback;

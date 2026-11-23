-- Druthion One -- security verification for 20260913200000 (transaction RLS).
--
-- ============================================================================
-- ⚠️ THIS FILE TESTS ISOLATION, NOT CONFIGURATION.
-- ============================================================================
-- Counting policies proves nothing: twenty-four that all read `using (true)`
-- count the same as twenty-four correct ones. Every assertion SIGNS IN as a
-- specific user and asks what that user can actually do.
--
--     set local role authenticated;   -- stop being the owner
--     set local test.auth_uid         -- become a known user
--
-- ⚠️ A table's OWNER bypasses RLS entirely, so a test that forgets `set role`
--    passes against a completely open database. `assert_not_owner` refuses to
--    run at all if the role did not change.
--
-- ── The nine users the fixture provides ────────────────────────────────────
--     alice     Tenant A, everything
--     bob       Tenant B, everything
--     carol     Tenant A, READ only
--     dave      Tenant A, no grants
--     payer     Tenant A, MFIN_MO_PAYMENT only
--     receiver  Tenant A, MFIN_MI_RECEIPT only
--     mipay     Tenant A, MFIN_MI_PAYMENT only   ⚠️ maps to no table
--     morec     Tenant A, MFIN_MO_RECEIPT only   ⚠️ maps to no table
--     inv       Tenant A, MFIN_MI_INVOICE only
--
-- HOW TO RUN
--   psql … -f mfin_transaction_rls_fixture.sql
--   psql … -f ../migrations/20260913200000_mfin_transaction_rls.sql
--   psql … -f mfin_transaction_rls_test.sql
--
-- Changes nothing: ends in ROLLBACK. Tests 13-16 (ACLs and the rollback
-- round-trip) need real committed state and live in mfin_transaction_rls_verify.sh.

\set ON_ERROR_STOP on

begin;

create or replace function pg_temp.sign_in(p_uid text) returns void language plpgsql as $$
begin
  execute format('set local role authenticated');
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

do $$
declare
  ALICE    constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';
  BOB      constant text := 'bbbbbbbb-0000-4000-8000-00000000000b';
  CAROL    constant text := 'cccccccc-0000-4000-8000-00000000000c';
  DAVE     constant text := 'dddddddd-0000-4000-8000-00000000000d';
  PAYER    constant text := '11111111-0000-4000-8000-000000000001';
  RECEIVER constant text := '22222222-0000-4000-8000-000000000002';
  MIPAY    constant text := '33333333-0000-4000-8000-000000000003';
  MOREC    constant text := '44444444-0000-4000-8000-000000000004';
  INV      constant text := '55555555-0000-4000-8000-000000000005';

  v_count int;
  v_id uuid;
  -- Collected as the OWNER, so a Tenant B row can be named directly rather than
  -- through a query RLS already filtered.
  a_ar uuid; b_ar uuid; a_ap uuid; b_ap uuid;
  a_pay uuid; b_pay uuid; a_rec uuid; b_rec uuid;
  b_ar_line uuid; b_ap_line uuid; b_pa uuid; b_ra uuid;
begin
  select id into a_ar  from druthion_test.ar_invoice where organization_id = 1;
  select id into b_ar  from druthion_test.ar_invoice where organization_id = 2;
  select id into a_ap  from druthion_test.ap_invoice where organization_id = 1;
  select id into b_ap  from druthion_test.ap_invoice where organization_id = 2;
  select id into a_pay from druthion_test.payment    where organization_id = 1;
  select id into b_pay from druthion_test.payment    where organization_id = 2;
  select id into a_rec from druthion_test.receipt    where organization_id = 1;
  select id into b_rec from druthion_test.receipt    where organization_id = 2;
  select id into b_ar_line from druthion_test.ar_invoice_line where ar_invoice_id = b_ar;
  select id into b_ap_line from druthion_test.ap_invoice_line where ap_invoice_id = b_ap;
  select id into b_pa from druthion_test.payment_allocation where payment_id = b_pay;
  select id into b_ra from druthion_test.receipt_allocation where receipt_id = b_rec;

  -- ══════════════════════════════════════════════════════════════════════
  -- 1. Money In invoice user reads their OWN AR invoice.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  perform pg_temp.assert_not_owner();
  if pg_temp.visible('ar_invoice') <> 1 then
    raise exception 'FAIL 1: Alice sees % AR invoices, expected her tenant''s 1.', pg_temp.visible('ar_invoice');
  end if;
  raise notice 'PASS 1  Money In invoice user reads their own AR invoice';

  -- ══════════════════════════════════════════════════════════════════════
  -- 2. …and cannot read another tenant's, by filter OR by primary key.
  -- ══════════════════════════════════════════════════════════════════════
  select count(*) into v_count from druthion_test.ar_invoice where organization_id = 2;
  if v_count <> 0 then raise exception 'FAIL 2a: TENANT LEAK -- Alice reads Tenant B AR invoices by filter.'; end if;
  select count(*) into v_count from druthion_test.ar_invoice where id = b_ar;
  if v_count <> 0 then raise exception 'FAIL 2b: TENANT LEAK -- Alice reads a Tenant B AR invoice by id.'; end if;
  -- The mirror, so this is isolation rather than a one-directional accident.
  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.ar_invoice where id = a_ar;
  if v_count <> 0 then raise exception 'FAIL 2c: TENANT LEAK -- Bob reads a Tenant A AR invoice.'; end if;
  raise notice 'PASS 2  neither tenant reads the other''s AR invoice, by filter or by id, in either direction';

  -- ══════════════════════════════════════════════════════════════════════
  -- 3. The AR line inherits its invoice's tenancy AND its interface code.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  if pg_temp.visible('ar_invoice_line') <> 1 then
    raise exception 'FAIL 3a: Alice sees % AR lines, expected 1.', pg_temp.visible('ar_invoice_line');
  end if;
  select count(*) into v_count from druthion_test.ar_invoice_line where id = b_ar_line;
  if v_count <> 0 then raise exception 'FAIL 3b: TENANT LEAK -- Alice reads a Tenant B AR invoice line.'; end if;

  -- ⚠️ THE CODE-INHERITANCE HALF. `inv` holds ONLY MFIN_MI_INVOICE. If lines had
  --    been given a code of their own she would see none — a working grant
  --    rendering an empty screen, which is the defect the definer resolver
  --    exists to prevent.
  perform pg_temp.sign_in(INV);
  if pg_temp.visible('ar_invoice_line') <> 1 then
    raise exception 'FAIL 3c: a user holding only MFIN_MI_INVOICE sees % AR lines, expected 1. Lines must inherit the invoice''s code.', pg_temp.visible('ar_invoice_line');
  end if;
  raise notice 'PASS 3  AR lines inherit both the tenancy and the interface code of their invoice';

  -- ══════════════════════════════════════════════════════════════════════
  -- 4. The Money Out equivalent.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  if pg_temp.visible('ap_invoice') <> 1 then raise exception 'FAIL 4a: Alice cannot read her own AP invoice.'; end if;
  if pg_temp.visible('ap_invoice_line') <> 1 then raise exception 'FAIL 4b: Alice cannot read her own AP line.'; end if;
  select count(*) into v_count from druthion_test.ap_invoice where id = b_ap;
  if v_count <> 0 then raise exception 'FAIL 4c: TENANT LEAK -- Alice reads a Tenant B AP invoice.'; end if;
  select count(*) into v_count from druthion_test.ap_invoice_line where id = b_ap_line;
  if v_count <> 0 then raise exception 'FAIL 4d: TENANT LEAK -- Alice reads a Tenant B AP line.'; end if;
  -- ⚠️ And the AP invoice is NOT opened by the Money In grant.
  perform pg_temp.sign_in(INV);
  if pg_temp.visible('ap_invoice') <> 0 then
    raise exception 'FAIL 4e: a user holding only MFIN_MI_INVOICE reads AP invoices. Money In must not open Money Out.';
  end if;
  raise notice 'PASS 4  AP invoice and line isolate the same way, and Money In does not open them';

  -- ══════════════════════════════════════════════════════════════════════
  -- 5. A Money Out payment user reads their own payment ONLY.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(PAYER);
  if pg_temp.visible('payment') <> 1 then
    raise exception 'FAIL 5a: a MFIN_MO_PAYMENT holder sees % payments, expected her tenant''s 1.', pg_temp.visible('payment');
  end if;
  select count(*) into v_count from druthion_test.payment where id = b_pay;
  if v_count <> 0 then raise exception 'FAIL 5b: TENANT LEAK -- payer reads a Tenant B payment.'; end if;
  -- The grant is for payments; it opens nothing else.
  if pg_temp.visible('ar_invoice') <> 0 then raise exception 'FAIL 5c: MFIN_MO_PAYMENT opened ar_invoice.'; end if;
  if pg_temp.visible('receipt') <> 0 then raise exception 'FAIL 5d: MFIN_MO_PAYMENT opened receipt.'; end if;
  raise notice 'PASS 5  MFIN_MO_PAYMENT reads its own tenant''s payments and nothing else';

  -- ══════════════════════════════════════════════════════════════════════
  -- 6. ⚠️ MFIN_MI_PAYMENT ALONE EXPOSES NO PAYMENT.
  --
  -- The assertion this whole interface map exists for. `MFIN_MI_PAYMENT` is a
  -- registered page — "payments received from customers" — and the live schema
  -- has no table for it: `payment.vendor_id` reaches a vendor and nothing else.
  --
  -- If somebody ever writes the shorter policy
  --   array['MFIN_MI_PAYMENT','MFIN_MO_PAYMENT']
  -- this test is what fails. Without it, a Money-In-only user would silently
  -- gain every vendor their organization pays and every amount.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(MIPAY);
  v_count := pg_temp.visible('payment');
  if v_count <> 0 then
    raise exception 'FAIL 6: a user holding ONLY MFIN_MI_PAYMENT reads % payment row(s). That code maps to no table; if a policy ORs it with MFIN_MO_PAYMENT, Money In sees Money Out.', v_count;
  end if;
  if pg_temp.visible('payment_allocation') <> 0 then
    raise exception 'FAIL 6b: MFIN_MI_PAYMENT alone exposes payment allocations.';
  end if;
  raise notice 'PASS 6  MFIN_MI_PAYMENT alone exposes no payment and no allocation';

  -- ══════════════════════════════════════════════════════════════════════
  -- 7. A Money In receipt user reads their own receipt ONLY.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(RECEIVER);
  if pg_temp.visible('receipt') <> 1 then
    raise exception 'FAIL 7a: a MFIN_MI_RECEIPT holder sees % receipts, expected 1.', pg_temp.visible('receipt');
  end if;
  select count(*) into v_count from druthion_test.receipt where id = b_rec;
  if v_count <> 0 then raise exception 'FAIL 7b: TENANT LEAK -- receiver reads a Tenant B receipt.'; end if;
  if pg_temp.visible('payment') <> 0 then raise exception 'FAIL 7c: MFIN_MI_RECEIPT opened payment.'; end if;
  raise notice 'PASS 7  MFIN_MI_RECEIPT reads its own tenant''s receipts and nothing else';

  -- ══════════════════════════════════════════════════════════════════════
  -- 8. ⚠️ MFIN_MO_RECEIPT ALONE EXPOSES NO RECEIPT. The mirror of test 6.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(MOREC);
  v_count := pg_temp.visible('receipt');
  if v_count <> 0 then
    raise exception 'FAIL 8: a user holding ONLY MFIN_MO_RECEIPT reads % receipt row(s). That code maps to no table.', v_count;
  end if;
  if pg_temp.visible('receipt_allocation') <> 0 then
    raise exception 'FAIL 8b: MFIN_MO_RECEIPT alone exposes receipt allocations.';
  end if;
  raise notice 'PASS 8  MFIN_MO_RECEIPT alone exposes no receipt and no allocation';

  -- ══════════════════════════════════════════════════════════════════════
  -- 9. ⚠️ A CROSS-TENANT PAYMENT ALLOCATION IS DENIED — to BOTH tenants.
  --
  -- Created here as the OWNER, because the INSERT policy correctly refuses it.
  -- The row exists; the question is who can see it. Scoping by the payment alone
  -- would show it to Alice, by the invoice alone to Bob. Both are leaks: A's
  -- money applied to B's debt, and B's invoice amount disclosed to A.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_out();
  insert into druthion_test.payment_allocation (payment_id, ap_invoice_id, allocated_txn_amount)
  values (a_pay, b_ap, 50) returning id into v_id;

  perform pg_temp.sign_in(ALICE);
  select count(*) into v_count from druthion_test.payment_allocation where id = v_id;
  if v_count <> 0 then
    raise exception 'FAIL 9a: TENANT LEAK -- Alice reads an allocation joining her payment to a Tenant B invoice. The policy is scoping by the PAYMENT path alone.';
  end if;
  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.payment_allocation where id = v_id;
  if v_count <> 0 then
    raise exception 'FAIL 9b: TENANT LEAK -- Bob reads an allocation against his invoice paid from Tenant A. The policy is scoping by the INVOICE path alone.';
  end if;
  perform pg_temp.sign_out();
  delete from druthion_test.payment_allocation where id = v_id;

  -- …and neither tenant can CREATE one.
  perform pg_temp.sign_in(ALICE);
  begin
    insert into druthion_test.payment_allocation (payment_id, ap_invoice_id, allocated_txn_amount)
    values (a_pay, b_ap, 50);
    raise exception 'FAIL 9c: CROSS-TENANT WRITE -- Alice allocated her payment against a Tenant B invoice.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 9c%' then raise; end if; null;
  end;
  raise notice 'PASS 9  a cross-tenant payment allocation is invisible to BOTH tenants and creatable by neither';

  -- ══════════════════════════════════════════════════════════════════════
  -- 10. The receipt-allocation mirror.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_out();
  insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount)
  values (a_rec, b_ar, 50) returning id into v_id;

  perform pg_temp.sign_in(ALICE);
  select count(*) into v_count from druthion_test.receipt_allocation where id = v_id;
  if v_count <> 0 then raise exception 'FAIL 10a: TENANT LEAK -- Alice reads a cross-tenant receipt allocation.'; end if;
  perform pg_temp.sign_in(BOB);
  select count(*) into v_count from druthion_test.receipt_allocation where id = v_id;
  if v_count <> 0 then raise exception 'FAIL 10b: TENANT LEAK -- Bob reads a cross-tenant receipt allocation.'; end if;
  perform pg_temp.sign_out();
  delete from druthion_test.receipt_allocation where id = v_id;

  perform pg_temp.sign_in(ALICE);
  begin
    insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount)
    values (a_rec, b_ar, 50);
    raise exception 'FAIL 10c: CROSS-TENANT WRITE -- Alice allocated her receipt against a Tenant B invoice.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 10c%' then raise; end if; null;
  end;
  raise notice 'PASS 10 a cross-tenant receipt allocation is invisible to BOTH tenants and creatable by neither';

  -- ══════════════════════════════════════════════════════════════════════
  -- 11. CREATE cannot cross a tenant boundary — direct or inherited.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(ALICE);
  begin
    insert into druthion_test.ar_invoice (organization_id, invoice_number, total_txn_amount)
    values (2, 'AR-X', 1);
    raise exception 'FAIL 11a: CROSS-TENANT WRITE -- Alice created an AR invoice in Tenant B.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 11a%' then raise; end if; null;
  end;
  -- ⚠️ The inherited spelling: no organization is named at all, a foreign PARENT is.
  begin
    insert into druthion_test.ar_invoice_line (ar_invoice_id, line_number, line_amount)
    values (b_ar, 9, 1);
    raise exception 'FAIL 11b: CROSS-TENANT WRITE -- Alice added a line to a Tenant B AR invoice.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 11b%' then raise; end if; null;
  end;
  begin
    -- ⚠️ legal_entity_id supplied: it is NOT NULL in production, and an insert
    --    omitting it would be refused by the constraint rather than by RLS --
    --    a false pass for a test whose whole point is the RLS refusal.
    insert into druthion_test.payment (organization_id, legal_entity_id, payment_number, transaction_amount)
    values (2, '00000000-0000-4000-8000-000000000002'::uuid, 'PM-X', 1);
    raise exception 'FAIL 11c: CROSS-TENANT WRITE -- Alice created a payment in Tenant B.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 11c%' then raise; end if; null;
  end;
  -- …and she CAN create in her own tenant, so this is isolation not paralysis.
  insert into druthion_test.ar_invoice (organization_id, invoice_number, total_txn_amount)
  values (1, 'AR-A2', 5) returning id into v_id;
  if v_id is null then raise exception 'FAIL 11d: Alice could not create in her OWN tenant.'; end if;
  raise notice 'PASS 11 CREATE is refused across a tenant boundary, by organization_id AND by foreign parent';

  -- ══════════════════════════════════════════════════════════════════════
  -- 12. UPDATE cannot move ownership.
  -- ══════════════════════════════════════════════════════════════════════
  begin
    update druthion_test.ar_invoice set organization_id = 2 where id = v_id;
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then raise exception 'FAIL 12a: TENANT ESCAPE -- Alice moved her AR invoice into Tenant B.'; end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 12a%' then raise; end if; null;
  end;
  select count(*) into v_count from druthion_test.ar_invoice where id = v_id and organization_id = 1;
  if v_count <> 1 then raise exception 'FAIL 12b: the AR invoice did not stay in Tenant A.'; end if;

  -- ⚠️ REPARENTING: no organization_id is touched at all. Alice re-points her own
  --    line at a Tenant B invoice. This is what the write-side clause refuses.
  select id into v_id from druthion_test.ar_invoice_line limit 1;
  begin
    update druthion_test.ar_invoice_line set ar_invoice_id = b_ar where id = v_id;
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then raise exception 'FAIL 12c: TENANT ESCAPE -- Alice reparented a line onto a Tenant B invoice.'; end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 12c%' then raise; end if; null;
  end;

  -- ⚠️ And the allocation version: re-point the INVOICE half at another tenant.
  select id into v_id from druthion_test.payment_allocation limit 1;
  begin
    update druthion_test.payment_allocation set ap_invoice_id = b_ap where id = v_id;
    get diagnostics v_count = ROW_COUNT;
    if v_count > 0 then raise exception 'FAIL 12d: TENANT ESCAPE -- Alice pointed an allocation at a Tenant B invoice.'; end if;
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL 12d%' then raise; end if; null;
  end;
  raise notice 'PASS 12 UPDATE cannot move ownership -- not by organization_id, not by reparenting a line or an allocation';

  -- ══════════════════════════════════════════════════════════════════════
  -- Supporting: no grants at all reads nothing; READ-only cannot write.
  -- ══════════════════════════════════════════════════════════════════════
  perform pg_temp.sign_in(DAVE);
  for v_count in
    select pg_temp.visible(t) from unnest(array[
      'ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
      'payment','payment_allocation','receipt','receipt_allocation']) as t
  loop
    if v_count <> 0 then raise exception 'FAIL: a user with no grants reads % row(s).', v_count; end if;
  end loop;

  perform pg_temp.sign_in(CAROL);
  if pg_temp.visible('ar_invoice') = 0 then raise exception 'FAIL: a READ-only user in Tenant A cannot read.'; end if;
  begin
    insert into druthion_test.ar_invoice (organization_id, invoice_number, total_txn_amount) values (1, 'AR-C', 1);
    raise exception 'FAIL: a user without CREATE inserted an AR invoice.';
  exception
    when insufficient_privilege then null;
    when others then if sqlstate = 'P0001' and sqlerrm like 'FAIL: a user without CREATE%' then raise; end if; null;
  end;
  raise notice 'PASS    no grants reads nothing; READ-only reads but cannot create';

  perform pg_temp.sign_out();
end $$;

-- The policies that now exist, for the record.
reset role;
select tablename, policyname, cmd,
       case when qual is null then '-' else 'USING' end as read_side,
       case when with_check is null then '-' else 'WITH CHECK' end as write_side
from pg_policies
where schemaname = 'druthion_test'
  and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                    'payment','payment_allocation','receipt','receipt_allocation')
order by tablename, cmd;

-- ══════════════════════════════════════════════════════════════════════════
-- 16. No DELETE policy, no FOR ALL policy, no unconditional policy, and no
--     policy naming both a Money In and a Money Out code.
-- ══════════════════════════════════════════════════════════════════════════
do $$
declare v_detail text;
begin
  select string_agg(tablename || '.' || policyname || ' (' || cmd || ')', ', ') into v_detail
  from pg_policies
  where schemaname = 'druthion_test' and cmd in ('DELETE', 'ALL')
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
  if v_detail is not null then
    raise exception 'FAIL 16a: a DELETE-capable policy exists on a transaction table: %.', v_detail;
  end if;
  -- ⚠️ `cmd in ('DELETE','ALL')`, not just 'DELETE'. A `for all` policy grants
  --    delete too and checking only the literal would miss it entirely.
  raise notice 'PASS 16a no DELETE policy, and no FOR ALL policy, on any of the eight';

  select string_agg(tablename || '.' || policyname, ', ') into v_detail
  from pg_policies
  where schemaname = 'druthion_test' and (qual = 'true' or with_check = 'true')
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
  if v_detail is not null then
    raise exception 'FAIL 16b: unconditional policy/policies: %.', v_detail;
  end if;
  raise notice 'PASS 16b no policy uses an unconditional true';

  -- ⚠️ THE DIRECTION ASSERTION. Each policy above names exactly one code and
  --    reads correctly alone; what this guards is somebody later "simplifying"
  --    two policies into one with a two-element array.
  select string_agg(tablename || '.' || policyname, ', ') into v_detail
  from pg_policies
  where schemaname = 'druthion_test'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_%'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_%';
  if v_detail is not null then
    raise exception 'FAIL 16c: policy/policies name BOTH a Money In and a Money Out code: %. The privilege function ORs its array.', v_detail;
  end if;
  raise notice 'PASS 16c no policy mixes a Money In and a Money Out interface code';

  -- Stage 1 untouched, ledger still shut.
  select count(*)::text into v_detail from pg_policies
  where schemaname = 'druthion_test' and tablename in ('customer','vendor');
  if v_detail::int <> 8 then raise exception 'FAIL: customer/vendor hold % policies, expected 8.', v_detail; end if;

  select string_agg(distinct tablename, ', ') into v_detail from pg_policies
  where schemaname = 'druthion_test'
    and tablename in ('journal_entry','journal_entry_line','posting_batch');
  if v_detail is not null then
    raise exception 'FAIL: a ledger table has acquired a policy (%). Stage 2A does not touch the ledger.', v_detail;
  end if;
  raise notice 'PASS    Stage 1 policies intact (8), ledger still policy-free';
  raise notice '--- MFIN transaction RLS verified ---';
end $$;

rollback;

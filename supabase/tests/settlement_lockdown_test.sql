-- Behaviour suite for 20260915090000_mfin_settlement_write_lockdown.
--
-- Run AFTER the fixture, AFTER Stage 2A, and AFTER the lockdown. The things
-- that need committed state on both sides of an apply -- the pre-lockdown
-- counterfactual, the rollback, the ACL round trip -- live in
-- settlement_lockdown_verify.sh instead.
--
-- Every probe runs as `authenticated` with a real auth.uid(), because the
-- authorization chain hangs off auth.uid() and testing as the owner would
-- prove nothing about what a client can do.

\set ON_ERROR_STOP on

-- ⚠️ Tallied, not merely printed. A suite whose only signal is NOTICE passes
--    when it is broken: psql's exit status ignores notices. Every result is
--    recorded, the closing block RAISES on any failure, and it also asserts the
--    expected COUNT -- so a check deleted, skipped, or lost to an early return
--    is itself a failure.
drop table if exists pg_temp.t_result;
create temporary table pg_temp.t_result (seq serial, pass boolean, label text);

create or replace function pg_temp.ok(p_pass boolean, p_label text) returns void
language plpgsql as $$
begin
  insert into pg_temp.t_result (pass, label) values (coalesce(p_pass, false), p_label);
  raise notice '%', case when coalesce(p_pass, false) then 'PASS ' else 'FAIL ' end || p_label;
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

do $$
declare
  -- Tenant A's full-access user, from the Stage 2A fixture.
  A_FULL constant text := 'aaaaaaaa-0000-4000-8000-00000000000a';  -- Alice: tenant A, FINALL (both directions)
  r text; v_n int; v_rcpt uuid; v_inv uuid; v_pay uuid; v_ap uuid;
begin
  select r.id, i.id into v_rcpt, v_inv
  from druthion_test.receipt r
  join druthion_test.ar_invoice i on i.organization_id = r.organization_id
  where r.organization_id = 1 limit 1;

  select p.id, i.id into v_pay, v_ap
  from druthion_test.payment p
  join druthion_test.ap_invoice i on i.organization_id = p.organization_id
  where p.organization_id = 1 limit 1;

  perform pg_temp.ok(v_rcpt is not null and v_inv is not null and v_pay is not null and v_ap is not null,
    '0  fixture supplies a same-tenant receipt/invoice and payment/bill pair');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 1. Direct INSERT is refused, LOUDLY, on all four ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ 42501 is insufficient_privilege. Stage 2A established that the two
  --    refusal modes reach a client completely differently: a write with the
  --    grant but no matching policy returns 0 rows SILENTLY, which a browser
  --    cannot tell from "nothing matched". Removing the GRANT is what makes the
  --    refusal arrive as an error. So the SQLSTATE is the assertion, not merely
  --    "it did not work".
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, format(
      'insert into druthion_test.receipt_allocation (receipt_id, ar_invoice_id, allocated_txn_amount, allocated_func_amount)
       values (%L, %L, 1.0000, 1.0000)', v_rcpt, v_inv)) = '42501',
    '1  receipt_allocation INSERT -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, format(
      'insert into druthion_test.payment_allocation (payment_id, ap_invoice_id, allocated_txn_amount, allocated_func_amount)
       values (%L, %L, 1.0000, 1.0000)', v_pay, v_ap)) = '42501',
    '1b payment_allocation INSERT -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL,
      'insert into druthion_test.receipt (organization_id, legal_entity_id, receipt_number)
       values (1, ''00000000-0000-4000-8000-000000000001''::uuid, ''RC-X'')') = '42501',
    '1c receipt INSERT -> 42501');

  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL,
      'insert into druthion_test.payment (organization_id, legal_entity_id, payment_number)
       values (1, ''00000000-0000-4000-8000-000000000001''::uuid, ''PM-X'')') = '42501',
    '1d payment INSERT -> 42501');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 2. Direct UPDATE is refused, LOUDLY, on all four ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'update druthion_test.receipt_allocation set allocated_txn_amount = 999') = '42501',
    '2  receipt_allocation UPDATE -> 42501');
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'update druthion_test.payment_allocation set allocated_txn_amount = 999') = '42501',
    '2b payment_allocation UPDATE -> 42501');
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'update druthion_test.receipt set transaction_amount = 999') = '42501',
    '2c receipt UPDATE -> 42501');
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'update druthion_test.payment set transaction_amount = 999') = '42501',
    '2d payment UPDATE -> 42501');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 3. DELETE was already gone and still is ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- Stage 2A's lockdown. Re-checked here because "must remain none" is a
  -- requirement of THIS migration, and a requirement nobody tests is a wish.
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'delete from druthion_test.receipt_allocation') = '42501',
    '3  receipt_allocation DELETE -> 42501');
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'delete from druthion_test.payment_allocation') = '42501',
    '3b payment_allocation DELETE -> 42501');
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'delete from druthion_test.receipt') = '42501',
    '3c receipt DELETE -> 42501');
  perform pg_temp.ok(
    pg_temp.sqlstate_of(A_FULL, 'delete from druthion_test.payment') = '42501',
    '3d payment DELETE -> 42501');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 4. ⚠️ READS ARE UNTOUCHED. The way this file could do real damage ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.ok(
    -- ⚠️ `select`, not `perform`. PERFORM is PL/pgSQL, not SQL, so EXECUTE
    --    cannot run it -- the probe raised a syntax error and reported the
    --    lockdown had broken reads. It had not; 4b and 4c below were passing
    --    the whole time, which is what gave the test bug away.
    pg_temp.sqlstate_of(A_FULL, 'select 1 from druthion_test.receipt_allocation') = 'NO-ERROR',
    '4  SELECT on receipt_allocation still permitted');

  -- ⚠️ Permitted is not the same as WORKING. A lockdown that left the grant but
  --    broke the policy would pass the check above and return an empty screen.
  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', A_FULL, true);
  select count(*) into v_n from druthion_test.receipt_allocation;
  perform set_config('role','none',true);
  perform pg_temp.ok(v_n = 1, '4b …and it returns tenant A''s row, not an empty set');

  perform set_config('role','authenticated',true);
  perform set_config('test.auth_uid', A_FULL, true);
  select count(*) into v_n from druthion_test.receipt;
  perform set_config('role','none',true);
  perform pg_temp.ok(v_n = 1, '4c receipt SELECT returns exactly tenant A''s row');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 5. Nothing landed. A refused write must leave no residue ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.ok((select count(*) from druthion_test.receipt_allocation) = 2,
    '5  receipt_allocation still holds exactly the 2 seeded rows');
  perform pg_temp.ok((select count(*) from druthion_test.payment_allocation) = 2,
    '5b payment_allocation still holds exactly the 2 seeded rows');
  perform pg_temp.ok((select count(*) from druthion_test.receipt) = 2
                 and (select count(*) from druthion_test.payment) = 2,
    '5c receipt and payment row counts unchanged');
  perform pg_temp.ok((select count(*) from druthion_test.receipt_allocation
                       where allocated_txn_amount = 999) = 0,
    '5d no refused UPDATE partially applied');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 6. The ACL, read from relacl rather than inferred ---';
  -- ══════════════════════════════════════════════════════════════════════════
  -- ⚠️ NOT has_table_privilege(): it answers true through a PUBLIC grant and
  --    cannot distinguish the two cases, which need different fixes.
  select count(*) into v_n
  from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname='druthion_test'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname='authenticated' and a.privilege_type in ('INSERT','UPDATE');
  perform pg_temp.ok(v_n = 0, '6  zero direct INSERT/UPDATE grants remain for authenticated');

  select count(*) into v_n
  from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname='druthion_test'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname='authenticated' and a.privilege_type='SELECT';
  perform pg_temp.ok(v_n = 4, '6b all four SELECT grants survive');

  select count(*) into v_n
  from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname='druthion_test'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname='service_role' and a.privilege_type in ('INSERT','UPDATE','DELETE');
  perform pg_temp.ok(v_n = 12, '6c service_role keeps all 12 write grants');

  select count(*) into v_n
  from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a
  where n.nspname='druthion_test'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and a.grantee = 0;
  perform pg_temp.ok(v_n = 0, '6d PUBLIC holds nothing on the settlement tables');

  select count(*) into v_n
  from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  cross join lateral aclexplode(cl.relacl) a join pg_roles g on g.oid = a.grantee
  where n.nspname='druthion_test'
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')
    and g.rolname='anon';
  perform pg_temp.ok(v_n = 0, '6e anon holds nothing on the settlement tables');

  -- ══════════════════════════════════════════════════════════════════════════
  raise notice '--- 7. Out of scope: Stage 2A intact, invoice tables untouched ---';
  -- ══════════════════════════════════════════════════════════════════════════
  perform pg_temp.ok(
    (select count(*) from pg_policies where schemaname='druthion_test'
      and tablename in ('payment','payment_allocation','receipt','receipt_allocation')) = 12,
    '7  Stage 2A''s 12 settlement policies untouched');

  perform pg_temp.ok(
    (select count(*) from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
      where n.nspname='druthion_test' and cl.relrowsecurity
        and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation')) = 4,
    '7b RLS still enabled on all four');

  -- ⚠️ The restore point must hold EXACTLY the 8 rows this migration removed,
  --    all REVOKED. A ninth would make the rollback grant something that was
  --    never held.
  perform pg_temp.ok(
    (select count(*) from druthion_test.acl_restore_point
      where migration='20260915090000_mfin_settlement_write_lockdown') = 8,
    '7c restore point holds exactly 8 rows for this migration');
  perform pg_temp.ok(
    (select count(*) from druthion_test.acl_restore_point
      where migration='20260915090000_mfin_settlement_write_lockdown' and change <> 'REVOKED') = 0,
    '7d …all of them REVOKED, none GRANTED');
  perform pg_temp.ok(
    (select count(*) from druthion_test.acl_restore_point
      where migration='20260915090000_mfin_settlement_write_lockdown'
        and table_name in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')) = 0,
    '7e …and none of them names an invoice table');
end $$;

-- ============================================================================
-- Tally.
-- ============================================================================
do $$
declare v_total int; v_failed int; v_expected constant int := 30; r record;
begin
  select count(*), count(*) filter (where not pass) into v_total, v_failed from pg_temp.t_result;

  raise notice '';
  raise notice '════ %/% checks passed ════', v_total - v_failed, v_total;

  if v_failed > 0 then
    for r in select label from pg_temp.t_result where not pass order by seq loop
      raise warning 'FAILED: %', r.label;
    end loop;
    raise exception 'SETTLEMENT LOCKDOWN SUITE FAILED: % of % check(s) failed.', v_failed, v_total;
  end if;

  if v_total <> v_expected then
    raise exception 'SUITE INCOMPLETE: % check(s) ran, % expected. A check was lost, skipped, or added without updating this count.',
      v_total, v_expected;
  end if;

  raise notice 'Settlement lockdown behaviour suite green (% checks).', v_total;
end $$;

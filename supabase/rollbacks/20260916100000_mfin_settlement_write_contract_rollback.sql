-- Rollback for 20260916100000_mfin_settlement_write_contract.sql (Stage 2C.1).
--
-- ============================================================================
-- ⚠️ THIS DOES NOT REOPEN DIRECT WRITES, AND THAT IS DELIBERATE.
-- ============================================================================
-- Stage 2C.1 removed no grant. It found the four settlement tables unwritable
-- (20260915090000 made them so) and added an RPC path beside that state. So
-- undoing it means removing the RPC path and LEAVING THE TABLES UNWRITABLE --
-- the state the lockdown migration put them in, which is that file's to change,
-- not this one's.
--
-- A rollback that "restored" INSERT/UPDATE here would leave the database MORE
-- open than it was before Stage 2C.1 ran. That is not a rollback.
--
-- ============================================================================
-- ⚠️ IT REFUSES WHILE SETTLEMENT ROWS EXIST, AND WILL NOT BE TALKED OUT OF IT.
-- ============================================================================
-- PART 3 drops `accounting_book_id` from `receipt` and `payment`. On an empty
-- table that returns two columns nobody filled. On a populated one it destroys
-- the ledger anchor of every settlement ever recorded -- irreversibly, because
-- there is no other column and no derivation that could put it back.
--
-- So: rows present -> refuse, name the counts, change nothing. Removing the
-- write path from a system that has used it is a data decision, and the person
-- making it should make it explicitly rather than discover it afterwards.
--
-- ⚠️ IT NEVER TOUCHES STAGE 2A, THE LOCKDOWN, OR STAGE 2C.0. The 24 policies,
--    the revoked grants and the corrected AR interface mapping all belong to
--    earlier migrations. The closing assertion proves this file left them be.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'REMOVING THE STAGE 2C.1 SETTLEMENT WRITE CONTRACT.';
  raise warning 'Afterwards NOTHING can write the four settlement tables: the';
  raise warning 'RPCs are gone and the direct grants stay revoked. That is the';
  raise warning 'pre-2C.1 state, and it is an outage for any settlement screen.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- The data gate.
-- ============================================================================
do $$
declare
  v_r bigint; v_ra bigint; v_p bigint; v_pa bigint;
begin
  select count(*) into v_r  from mfin.receipt;
  select count(*) into v_ra from mfin.receipt_allocation;
  select count(*) into v_p  from mfin.payment;
  select count(*) into v_pa from mfin.payment_allocation;

  if v_r + v_ra + v_p + v_pa > 0 then
    raise exception
      'Settlement data exists: receipt %, receipt_allocation %, payment %, payment_allocation %. '
      'PART 3 of this rollback drops receipt.accounting_book_id and payment.accounting_book_id, '
      'which would destroy the ledger anchor of every one of those rows with nothing able to '
      'restore it. Decide what happens to the data first. Nothing was changed.',
      v_r, v_ra, v_p, v_pa;
  end if;

  raise notice 'Data gate passed: all four settlement tables are empty.';
end $$;

-- ============================================================================
-- PART 2 -- Drop the RPCs and their internals.
-- ============================================================================
drop function if exists mfin.fn_mfin_create_receipt(jsonb);
drop function if exists mfin.fn_mfin_create_payment(jsonb);
drop function if exists mfin.fn_mfin_allocate_receipt(jsonb);
drop function if exists mfin.fn_mfin_allocate_payment(jsonb);
drop function if exists mfin.fn_mfin_assert_entity_alignment(uuid, text, uuid);
drop function if exists mfin.fn_mfin_settlement_amount(text, text);
drop function if exists mfin.fn_mfin_recompute_ar_invoice_settlement(uuid);
drop function if exists mfin.fn_mfin_recompute_ap_invoice_settlement(uuid);

-- ⚠️ NOT dropped: fn_mfin_issue_document_number, fn_mfin_assert_tenant_fk,
--    fn_mfin_assert_payload_keys and every Stage 1/2A helper. They belong to
--    20260914100000 and earlier, and the invoice RPCs still call them.

-- ============================================================================
-- PART 3 -- Undo the schema hardening.
-- ============================================================================
alter table mfin.receipt drop column if exists accounting_book_id;
alter table mfin.payment drop column if exists accounting_book_id;
-- The FKs and the two book indexes go with the columns.

drop index if exists mfin.receipt_entity_number_uq;
drop index if exists mfin.payment_entity_number_uq;
drop index if exists mfin.receipt_allocation_receipt_idx;
drop index if exists mfin.receipt_allocation_ar_invoice_idx;
drop index if exists mfin.payment_allocation_payment_idx;
drop index if exists mfin.payment_allocation_ap_invoice_idx;

alter table mfin.receipt            drop constraint if exists receipt_amount_positive_ck;
alter table mfin.receipt            drop constraint if exists receipt_func_amount_positive_ck;
alter table mfin.receipt            drop constraint if exists receipt_exchange_rate_positive_ck;
alter table mfin.payment            drop constraint if exists payment_amount_positive_ck;
alter table mfin.payment            drop constraint if exists payment_func_amount_positive_ck;
alter table mfin.payment            drop constraint if exists payment_exchange_rate_positive_ck;
alter table mfin.receipt_allocation drop constraint if exists receipt_alloc_txn_positive_ck;
alter table mfin.receipt_allocation drop constraint if exists receipt_alloc_func_positive_ck;
alter table mfin.payment_allocation drop constraint if exists payment_alloc_txn_positive_ck;
alter table mfin.payment_allocation drop constraint if exists payment_alloc_func_positive_ck;

-- ============================================================================
-- PART 4 -- Assertions. Prove this file removed only its own work.
-- ============================================================================
do $$
declare v_count int; v_writes text;
begin
  -- The lockdown must NOT have been reopened by the rollback.
  select string_agg(t || ':' || p, ', ' order by t, p) into v_writes
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t
  cross join unnest(array['INSERT','UPDATE','DELETE']) p
  where has_table_privilege('authenticated', format('mfin.%I', t), p);
  if v_writes is not null then
    raise exception 'FAIL: rolling back Stage 2C.1 left direct settlement writes open: %. Nothing has been committed.', v_writes;
  end if;

  -- Stage 2A's 24 policies, untouched.
  select count(*) into v_count from pg_policies
  where schemaname = 'mfin'
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line',
                      'payment','payment_allocation','receipt','receipt_allocation');
  if v_count <> 24 then
    raise exception 'FAIL: expected Stage 2A''s 24 policies to survive the rollback, found %. Nothing has been committed.', v_count;
  end if;

  -- ⚠️ Stage 2C.0's correction, untouched. The AR settlement policies must STILL
  --    name MFIN_MI_PAYMENT after this file runs. Reverting them here would undo
  --    a different migration and reintroduce the defect 20260915100000 fixed.
  select count(*) into v_count from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';
  if v_count <> 6 then
    raise exception 'FAIL: expected Stage 2C.0''s 6 MFIN_MI_PAYMENT policies to survive the rollback, found %. Nothing has been committed.', v_count;
  end if;

  -- Stage 2B's invoice RPCs, untouched.
  foreach v_writes in array array[
    'fn_mfin_create_ar_invoice(jsonb, jsonb)',
    'fn_mfin_create_ap_invoice(jsonb, jsonb)',
    'fn_mfin_issue_document_number(bigint, uuid, text, uuid)',
    'fn_mfin_assert_tenant_fk(bigint, text, uuid)',
    'fn_mfin_assert_payload_keys(jsonb, text[], text)'] loop
    if to_regprocedure('mfin.' || v_writes) is null then
      raise exception 'FAIL: the rollback removed Stage 2B''s %, which is not its to remove. Nothing has been committed.', v_writes;
    end if;
  end loop;

  raise notice 'Rollback assertions passed: settlement writes still closed, 24 policies intact, Stage 2C.0 intact, Stage 2B intact.';
end $$;

commit;

notify pgrst, 'reload schema';

-- Druthion One -- AR settlement authorization ownership correction (Stage 2C.0).
--
-- ============================================================================
-- WHAT THIS DOES
-- ============================================================================
-- Six policies, and nothing else. `receipt` and `receipt_allocation` stop
-- resolving their entitlement through `MFIN_MI_RECEIPT` and resolve it through
-- `MFIN_MI_PAYMENT` instead.
--
--   receipt             mfin_receipt_select / _insert / _update
--   receipt_allocation  mfin_receipt_allocation_select / _insert / _update
--
-- No table, no column, no grant, no index, no function, no route, no role.
--
-- ============================================================================
-- ⚠️ THE SEMANTIC DISTINCTION. READ THIS BEFORE "FIXING" THE NAMING.
-- ============================================================================
--   receipt (table)   = customer money RECEIVED    -- it carries customer_id
--   MFIN_MI_PAYMENT   = "Record payments received from customers."
--   MFIN_MI_RECEIPT   = "Receipts issued to customers."  -- a DOCUMENT, no table
--
-- Stage 2A (20260913200000) mapped `receipt` -> `MFIN_MI_RECEIPT` because the
-- table and the page share the word "receipt". The interface registry
-- (20260912100000, lines 176-177) shows that is the wrong page: the sentence
-- registered against MFIN_MI_PAYMENT is the definition of this table, and the
-- sentence registered against MFIN_MI_RECEIPT describes a document that has no
-- table in this schema.
--
-- ⚠️ A THIRD CONCEPT EXISTS AND IS NEITHER OF THESE: an unidentified bank
--    credit -- money arrived, nobody attributed it. It has no customer, which is
--    exactly why it cannot be a `receipt` row, and it has no table either.
--
-- After this migration AR mirrors AP exactly:
--
--   AP   payment, payment_allocation   -> MFIN_MO_PAYMENT   (Money Out - Payment)
--   AR   receipt, receipt_allocation   -> MFIN_MI_PAYMENT   (Money In  - Payment)
--
-- ============================================================================
-- ⚠️ WHAT THIS FILE WILL NOT DO
-- ============================================================================
--   * It grants NOTHING. PART 5 asserts the table ACL is byte-identical before
--     and after -- this is an ownership correction, not a permission expansion.
--   * It does not reopen the settlement write path. Direct INSERT/UPDATE stays
--     exactly as 20260915090000 left it; Stage 2C supplies the RPCs later.
--   * It does not touch `payment` or `payment_allocation`. AP is already right,
--     and changing it as collateral would be the defect this file is fixing.
--   * It does not touch the other 18 Stage 2A policies.
--   * It does not use a two-element array. `MFIN_MI_PAYMENT` REPLACES
--     `MFIN_MI_RECEIPT`; it is not added beside it. See PART 4.
--   * It does not rename the `receipt` table, or any page, route or label.
--   * It adds no DELETE policy. DELETE stays revoked on all eight tables.
--
-- Schema: mfin. Idempotent. Reversible:
--   supabase/rollbacks/20260915100000_mfin_ar_settlement_interface_correction_rollback.sql
-- Verified by:
--   supabase/tests/ar_settlement_interface_correction_test.sql
--   supabase/tests/ar_settlement_interface_correction_verify.sh
--
-- Depends on: 20260913200000 (creates the six policies this file replaces).

begin;

-- ============================================================================
-- PART 1 -- Preflight. Refuse rather than proceed on anything unexpected.
-- ============================================================================
do $$
declare
  v_missing text;
  v_count   int;
  v_wrong   text;
begin
  -- 1a. Both tables exist.
  select string_agg(t, ', ' order by t) into v_missing
  from unnest(array['receipt','receipt_allocation']) as t
  where to_regclass('mfin.' || quote_ident(t)) is null;
  if v_missing is not null then
    raise exception 'Table(s) missing from mfin: %. Nothing was changed.', v_missing;
  end if;

  -- 1b. The privilege function every policy below calls.
  select count(*) into v_count
  from pg_proc p join pg_namespace n on n.oid = p.pronamespace
  where n.nspname = 'admin' and p.proname = 'fn_has_interface_privilege_in_org';
  if v_count = 0 then
    raise exception 'admin.fn_has_interface_privilege_in_org() does not exist. Replacing the policies without it would lock the tables rather than re-own them. Nothing was changed.';
  end if;

  -- 1c. ⚠️ THE CODE THIS FILE MOVES TO MUST BE REGISTERED.
  --     If MFIN_MI_PAYMENT is not a registered MFIN interface, every corrected
  --     policy would evaluate false for everybody and AR settlement would go
  --     dark silently. That is the one failure worth refusing over.
  if not exists (
    select 1 from admin.application_interface ai
    join admin.application app on app.application_id = ai.application_id
    where app.application_code = 'MFIN' and ai.interface_code = 'MFIN_MI_PAYMENT')
  then
    raise exception 'MFIN_MI_PAYMENT is not registered under MFIN. Every corrected policy would deny everyone. Nothing was changed.';
  end if;

  -- 1d. ⚠️ DEPENDENCY GUARD. The six Stage 2A policies must be present. This
  --     file REPLACES them; creating them from nothing would mean Stage 2A was
  --     never applied and the other 18 policies are missing too.
  select count(*) into v_count
  from pg_policies
  where schemaname = 'mfin'
    and tablename in ('receipt','receipt_allocation')
    and policyname in ('mfin_receipt_select','mfin_receipt_insert','mfin_receipt_update',
                       'mfin_receipt_allocation_select','mfin_receipt_allocation_insert',
                       'mfin_receipt_allocation_update');
  if v_count <> 6 then
    raise exception
      'Expected the 6 Stage 2A policies on receipt / receipt_allocation, found %. '
      'Apply 20260913200000_mfin_transaction_rls first. Nothing was changed.', v_count;
  end if;

  -- 1e. Idempotency is a NOTICE, not a refusal -- a second run of a correct
  --     file must be a no-op, and PART 3 is drop/create so it already is.
  select string_agg(distinct tablename || '.' || policyname, ', ') into v_wrong
  from pg_policies
  where schemaname = 'mfin'
    and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';
  if v_wrong is null then
    raise notice 'Already corrected: no receipt policy names MFIN_MI_RECEIPT. This run is a no-op.';
  else
    raise notice 'Preflight passed. Policies still naming MFIN_MI_RECEIPT: %', v_wrong;
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Photograph the ACL. PART 5 compares against it.
--
-- ⚠️ A temporary table, not a persisted one. This file grants and revokes
--    nothing, so there is nothing for a rollback to restore and no
--    `acl_restore_point` row to write. The snapshot exists only to PROVE that,
--    inside this transaction, and it dies with the commit.
-- ============================================================================
create temporary table tmp_acl_before on commit drop as
select c.relname as table_name,
       coalesce(g.rolname, 'PUBLIC') as grantee,
       a.privilege_type
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
cross join lateral aclexplode(c.relacl) a
left join pg_roles g on g.oid = a.grantee
where n.nspname = 'mfin'
  and c.relname in ('payment','payment_allocation','receipt','receipt_allocation');

-- ============================================================================
-- PART 3 -- The six policies.
--
-- ⚠️ EVERY PREDICATE BELOW IS STAGE 2A'S, CHARACTER FOR CHARACTER, EXCEPT THE
--    INTERFACE CODE. Same resolver function, same organization path, same
--    privilege verb per operation, same USING + WITH CHECK pairing on UPDATE.
--    If a second thing changed here it would be impossible to tell which of the
--    two a later test failure was about.
-- ============================================================================

-- ── receipt → MFIN_MI_PAYMENT (direct) ─────────────────────────────────────
-- ⚠️ Money In only, mirroring `payment`'s Money Out. `receipt.customer_id`
--    reaches a customer and nothing else.
drop policy if exists mfin_receipt_select on mfin.receipt;
create policy mfin_receipt_select on mfin.receipt
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_PAYMENT'], 'READ'));

drop policy if exists mfin_receipt_insert on mfin.receipt;
create policy mfin_receipt_insert on mfin.receipt
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_PAYMENT'], 'CREATE'));

drop policy if exists mfin_receipt_update on mfin.receipt;
create policy mfin_receipt_update on mfin.receipt
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_PAYMENT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_PAYMENT'], 'UPDATE'));

-- ── receipt_allocation → MFIN_MI_PAYMENT, BOTH parents must agree ──────────
-- ⚠️ The dual resolver is Stage 2A's and is UNCHANGED. An allocation resolves
--    to an organization only when the receipt path and the AR invoice path
--    resolve to the SAME one; a row whose halves disagree stays invisible to
--    both tenants. Only the interface code moved.
drop policy if exists mfin_receipt_allocation_select on mfin.receipt_allocation;
create policy mfin_receipt_allocation_select on mfin.receipt_allocation
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
           array['MFIN_MI_PAYMENT'], 'READ'));

drop policy if exists mfin_receipt_allocation_insert on mfin.receipt_allocation;
create policy mfin_receipt_allocation_insert on mfin.receipt_allocation
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_PAYMENT'], 'CREATE'));

drop policy if exists mfin_receipt_allocation_update on mfin.receipt_allocation;
create policy mfin_receipt_allocation_update on mfin.receipt_allocation
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_PAYMENT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_PAYMENT'], 'UPDATE'));

-- ============================================================================
-- PART 4 -- Assert the shape of what was just written.
-- ============================================================================
do $$
declare v_count int; v_bad text;
begin
  -- 4a. Exactly six, and every one names the new code.
  select count(*) into v_count
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';
  if v_count <> 6 then
    raise exception 'Expected 6 receipt policies naming MFIN_MI_PAYMENT, found %.', v_count;
  end if;

  -- 4b. ⚠️ AND NOT ONE STILL NAMES THE OLD CODE. A two-element array would
  --     satisfy 4a on its own -- this is what makes the correction a REPLACEMENT
  --     rather than a widening. Holding MFIN_MI_RECEIPT must stop opening these
  --     tables, or the least-privilege half of the fix did not happen.
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';
  if v_bad is not null then
    raise exception 'These still name MFIN_MI_RECEIPT: %. The code must be REPLACED, never ORed beside the new one.', v_bad;
  end if;

  -- 4c. ⚠️ Stage 2A PART 7, re-asserted over the whole schema. This file keeps
  --     one code per policy and stays inside Money In, so the property holds --
  --     but it is re-proved here rather than assumed, because
  --     fn_has_interface_privilege_in_org ORs its array and a mixed policy would
  --     let Money In read Money Out.
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies
  where schemaname = 'mfin'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_%'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_%';
  if v_bad is not null then
    raise exception 'FAIL: policy/policies name BOTH a Money In and a Money Out code: %. Nothing has been committed.', v_bad;
  end if;

  -- 4d. AP untouched: its four policies still name MFIN_MO_PAYMENT.
  select count(*) into v_count
  from pg_policies
  where schemaname = 'mfin' and tablename in ('payment','payment_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_PAYMENT%';
  if v_count <> 6 then
    raise exception 'AP collateral damage: expected 6 payment policies naming MFIN_MO_PAYMENT, found %.', v_count;
  end if;

  -- 4e. No unconditional policy, and no DELETE or FOR ALL policy appeared.
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (btrim(coalesce(qual,'')) = 'true' or btrim(coalesce(with_check,'')) = 'true'
         or cmd in ('DELETE','ALL'));
  if v_bad is not null then
    raise exception 'FAIL: unconditional, DELETE or FOR ALL policy on a settlement table: %.', v_bad;
  end if;

  raise notice 'Policy check passed: 6 corrected, 0 naming the old code, AP untouched, no direction mixing.';
end $$;

-- ============================================================================
-- PART 5 -- ⚠️ ASSERT THIS MIGRATION GRANTED NOTHING.
--
-- The claim in the header is "ownership correction, not permission expansion",
-- and this is what makes it a measurement rather than a promise. The ACL over
-- all four settlement tables must be byte-identical to PART 2's photograph.
--
-- ⚠️ Deliberately NOT "assert the lockdown is in place". That would abort on a
--    database where 20260915090000 has not run -- including the Stage 2A-only
--    test path -- and it would be asserting somebody else's property. The
--    lockdown state is REPORTED below instead, so an operator sees it.
-- ============================================================================
do $$
declare v_diff text; v_writes text;
begin
  select string_agg(format('%s:%s:%s', table_name, grantee, privilege_type), ', ' order by 1)
    into v_diff
  from (
    (select table_name, grantee, privilege_type from tmp_acl_before
     except
     select c.relname, coalesce(g.rolname,'PUBLIC'), a.privilege_type
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
     cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid = a.grantee
     where n.nspname = 'mfin'
       and c.relname in ('payment','payment_allocation','receipt','receipt_allocation'))
    union all
    (select c.relname, coalesce(g.rolname,'PUBLIC'), a.privilege_type
     from pg_class c join pg_namespace n on n.oid = c.relnamespace
     cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid = a.grantee
     where n.nspname = 'mfin'
       and c.relname in ('payment','payment_allocation','receipt','receipt_allocation')
     except
     select table_name, grantee, privilege_type from tmp_acl_before)
  ) d(table_name, grantee, privilege_type);

  if v_diff is not null then
    raise exception 'FAIL: this migration changed the table ACL: %. It must change policies only. Nothing has been committed.', v_diff;
  end if;
  raise notice 'ACL check passed: not one grant added or removed on any settlement table.';

  -- Report, do not assert.
  select string_agg(t || ':' || p, ', ' order by t, p) into v_writes
  from unnest(array['payment','payment_allocation','receipt','receipt_allocation']) t
  cross join unnest(array['INSERT','UPDATE']) p
  where has_table_privilege('authenticated', format('mfin.%I', t), p);

  if v_writes is null then
    raise notice 'Settlement write lockdown is IN PLACE: `authenticated` holds no INSERT/UPDATE on any of the four. Stage 2C supplies the write path.';
  else
    raise notice '⚠️ `authenticated` still holds direct writes: %. 20260915090000 has not been applied here. This migration did not change that either way.', v_writes;
  end if;
end $$;

do $$
begin
  raise notice '--- AR settlement interface correction complete ---';
  raise notice '  receipt, receipt_allocation  ->  MFIN_MI_PAYMENT   (was MFIN_MI_RECEIPT)';
  raise notice '  payment, payment_allocation  ->  MFIN_MO_PAYMENT   (unchanged)';
  raise notice '  MFIN_MI_RECEIPT now maps to no table, exactly like MFIN_MO_RECEIPT.';
end $$;

commit;

-- ⚠️ PostgREST caches the schema, and RLS predicate changes take effect through
--    the same reload path as a new function. Harmless if the listener is absent.
notify pgrst, 'reload schema';

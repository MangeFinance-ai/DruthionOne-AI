-- Rollback for 20260915100000_mfin_ar_settlement_interface_correction.
--
-- Puts the six AR settlement policies back on `MFIN_MI_RECEIPT`, which is the
-- state 20260913200000 left them in.
--
-- ⚠️ THIS RESTORES A MAPPING THAT IS SEMANTICALLY WRONG, ON PURPOSE.
--    A rollback's job is to return the database to the previous state, not to a
--    better one. `receipt` holds customer money received and `MFIN_MI_PAYMENT`
--    is the page registered for exactly that -- so running this file reopens the
--    defect the forward migration closed. Run it only to undo a bad deploy, and
--    re-apply the forward file afterwards.
--
-- Grants nothing, revokes nothing, and asserts as much -- the forward migration
-- touched no ACL, so there is none to restore.
--
-- Schema: mfin. Idempotent.

begin;

-- ============================================================================
-- PART 0 -- Preflight.
-- ============================================================================
do $$
declare v_missing text; v_count int;
begin
  select string_agg(t, ', ' order by t) into v_missing
  from unnest(array['receipt','receipt_allocation']) as t
  where to_regclass('mfin.' || quote_ident(t)) is null;
  if v_missing is not null then
    raise exception 'Table(s) missing from mfin: %. Nothing was changed.', v_missing;
  end if;

  if not exists (
    select 1 from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'admin' and p.proname = 'fn_has_interface_privilege_in_org')
  then
    raise exception 'fn_has_interface_privilege_in_org() is absent. Recreating the policies without it would lock the tables. Nothing was changed.';
  end if;

  -- ⚠️ The code being restored must still be registered, for the same reason the
  --    forward file checks its own: an unregistered code denies everyone.
  if not exists (
    select 1 from admin.application_interface ai
    join admin.application app on app.application_id = ai.application_id
    where app.application_code = 'MFIN' and ai.interface_code = 'MFIN_MI_RECEIPT')
  then
    raise exception 'MFIN_MI_RECEIPT is not registered under MFIN. Restoring it would deny everyone. Nothing was changed.';
  end if;

  select count(*) into v_count
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation');
  if v_count <> 6 then
    raise exception 'Expected 6 policies on receipt / receipt_allocation, found %. Nothing was changed.', v_count;
  end if;
end $$;

create temporary table tmp_acl_before_rb on commit drop as
select c.relname as table_name, coalesce(g.rolname,'PUBLIC') as grantee, a.privilege_type
from pg_class c join pg_namespace n on n.oid = c.relnamespace
cross join lateral aclexplode(c.relacl) a left join pg_roles g on g.oid = a.grantee
where n.nspname = 'mfin'
  and c.relname in ('payment','payment_allocation','receipt','receipt_allocation');

-- ============================================================================
-- PART 1 -- The six, as 20260913200000 wrote them.
-- ============================================================================
drop policy if exists mfin_receipt_select on mfin.receipt;
create policy mfin_receipt_select on mfin.receipt
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'READ'));

drop policy if exists mfin_receipt_insert on mfin.receipt;
create policy mfin_receipt_insert on mfin.receipt
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'CREATE'));

drop policy if exists mfin_receipt_update on mfin.receipt;
create policy mfin_receipt_update on mfin.receipt
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['MFIN_MI_RECEIPT'], 'UPDATE'));

drop policy if exists mfin_receipt_allocation_select on mfin.receipt_allocation;
create policy mfin_receipt_allocation_select on mfin.receipt_allocation
  for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(
           mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
           array['MFIN_MI_RECEIPT'], 'READ'));

drop policy if exists mfin_receipt_allocation_insert on mfin.receipt_allocation;
create policy mfin_receipt_allocation_insert on mfin.receipt_allocation
  for insert to authenticated
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_RECEIPT'], 'CREATE'));

drop policy if exists mfin_receipt_allocation_update on mfin.receipt_allocation;
create policy mfin_receipt_allocation_update on mfin.receipt_allocation
  for update to authenticated
  using      (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_RECEIPT'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(
                mfin.fn_mfin_org_of_receipt_allocation(receipt_id, ar_invoice_id),
                array['MFIN_MI_RECEIPT'], 'UPDATE'));

-- ============================================================================
-- PART 2 -- Assertions.
-- ============================================================================
do $$
declare v_count int; v_bad text; v_diff text;
begin
  select count(*) into v_count
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_RECEIPT%';
  if v_count <> 6 then
    raise exception 'Expected 6 restored policies naming MFIN_MI_RECEIPT, found %.', v_count;
  end if;

  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies
  where schemaname = 'mfin' and tablename in ('receipt','receipt_allocation')
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_PAYMENT%';
  if v_bad is not null then
    raise exception 'These still name MFIN_MI_PAYMENT after the rollback: %.', v_bad;
  end if;

  -- Direction check survives the round trip.
  select string_agg(tablename || '.' || policyname, ', ') into v_bad
  from pg_policies
  where schemaname = 'mfin'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MI_%'
    and (coalesce(qual,'') || ' ' || coalesce(with_check,'')) like '%MFIN_MO_%';
  if v_bad is not null then
    raise exception 'FAIL: policy/policies name BOTH a Money In and a Money Out code: %.', v_bad;
  end if;

  select string_agg(format('%s:%s:%s', table_name, grantee, privilege_type), ', ' order by 1)
    into v_diff
  from (
    (select table_name, grantee, privilege_type from tmp_acl_before_rb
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
     select table_name, grantee, privilege_type from tmp_acl_before_rb)
  ) d(table_name, grantee, privilege_type);
  if v_diff is not null then
    raise exception 'FAIL: the rollback changed the table ACL: %.', v_diff;
  end if;

  raise notice '--- AR settlement interface correction rolled back ---';
  raise notice '  receipt, receipt_allocation  ->  MFIN_MI_RECEIPT   (Stage 2A state)';
  raise notice '  ⚠️ That mapping is the known defect. Re-apply the forward migration.';
end $$;

commit;

notify pgrst, 'reload schema';

-- Rollback for 20260915090000_mfin_settlement_write_lockdown.sql
--
-- ============================================================================
-- ⚠️ THIS REOPENS DIRECT WRITES TO THE FOUR SETTLEMENT TABLES.
-- ============================================================================
-- Afterwards a signed-in user holding `MFIN_MI_RECEIPT` or `MFIN_MO_PAYMENT`
-- CREATE can once again POST an allocation row directly, and nothing will
-- recompute the invoice it settles. The invoice keeps displaying
-- `paid_txn_amount = 0` while an allocation row says otherwise, silently.
--
-- Stage 2A's twelve policies do not prevent this. They never did -- they permit
-- the write, because the row is in the caller's own tenant. The grant was the
-- only thing stopping it.
--
-- It exists because every migration here has a counterpart and an emergency
-- needs a way back, NOT because running it is ever a routine choice.
--
-- ⚠️ THE ACL IS RESTORED FROM THE RESTORE POINT AND FROM NOTHING ELSE.
--    Not `grant insert, update on the four to authenticated` -- on a database
--    where one of those grants never existed, that would leave things MORE OPEN
--    than they started. A rollback that widens access is not a rollback.
--
-- ⚠️ IT NEVER TOUCHES STAGE 2A OR STAGE 2B. The closing assertions prove it did
--    not: 12 settlement policies, RLS still on, and the Stage 2B state compared
--    against a photograph taken at the top of this file -- UNCHANGED, whatever
--    the starting numbers were, rather than a hardcoded expectation that Stage
--    2B is installed (see PART 0).
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'REOPENING DIRECT WRITES ON THE SETTLEMENT TABLES.';
  raise warning 'Allocation rows become directly insertable again, and nothing';
  raise warning 'maintains the invoice balances they are supposed to move.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 0 -- Photograph what this rollback must NOT change.
--
-- ⚠️ Same correction the forward migration needed. The obvious spelling --
--    assert at the end that the invoice tables hold ZERO write grants -- is an
--    assertion that Stage 2B is INSTALLED, not that this file left it alone.
--    On a database where Stage 2B has not been applied it fires immediately and
--    makes the rollback unrunnable, which was measured, not imagined: it failed
--    exactly that way on first test.
--
--    So: measure before, compare after. Unchanged is the claim, and unchanged
--    is what gets checked -- at whatever the starting numbers happen to be.
-- ============================================================================
drop table if exists pg_temp.tmp_rb_before;
create temporary table pg_temp.tmp_rb_before as
select
  (select count(*) from unnest(array[
      'fn_mfin_create_ar_invoice(jsonb, jsonb)',
      'fn_mfin_create_ap_invoice(jsonb, jsonb)',
      'fn_mfin_update_ar_invoice(uuid, jsonb)',
      'fn_mfin_update_ap_invoice(uuid, jsonb)']) as f
    where to_regprocedure('app_audit.' || f) is not null)      as stage2b_rpcs,
  (select count(*) from pg_class cl
     join pg_namespace n on n.oid = cl.relnamespace
     cross join lateral aclexplode(cl.relacl) a
     join pg_roles g on g.oid = a.grantee
    where n.nspname = 'app_audit'
      and cl.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
      and g.rolname = 'authenticated'
      and a.privilege_type in ('INSERT','UPDATE'))                 as invoice_write_grants;

-- ============================================================================
-- PART 1 -- Reverse exactly the ACL changes this migration recorded.
-- ============================================================================
do $$
declare
  r record;
  v_granted int := 0;
  v_revoked int := 0;
  v_skipped int := 0;
begin
  if to_regclass('app_audit.acl_restore_point') is null then
    raise notice 'No restore point -- the forward migration never ran here, or its rollback already completed.';
    return;
  end if;

  -- 'REVOKED' before 'GRANTED': the database goes back through the state it
  -- passed through on the way forward. This migration only ever records
  -- REVOKED, but the ordering is kept so the block stays correct if it ever
  -- records both.
  for r in
    select table_name, grantee, privilege, change
    from app_audit.acl_restore_point
    where migration = '20260915090000_mfin_settlement_write_lockdown'
    order by change desc, table_name, grantee, privilege
  loop
    if to_regclass(format('app_audit.%I', r.table_name)) is null then
      raise notice 'SKIP  % % on % -- the table no longer exists', r.change, r.privilege, r.table_name;
      v_skipped := v_skipped + 1; continue;
    end if;
    if not exists (select 1 from pg_roles where rolname = r.grantee) then
      raise notice 'SKIP  % % on % -- the role % no longer exists', r.change, r.privilege, r.table_name, r.grantee;
      v_skipped := v_skipped + 1; continue;
    end if;

    -- ⚠️ The privilege is allow-listed rather than interpolated as an
    --    identifier: a privilege keyword is not one, `%I` would quote it into a
    --    syntax error, and leaving it raw in a file that runs with elevated
    --    rights would make a hand-edited row an injection point.
    if r.privilege not in ('SELECT','INSERT','UPDATE','DELETE') then
      raise exception 'Restore point row for %.% names privilege %, which this migration never changes. Refusing to execute it.',
        r.table_name, r.grantee, r.privilege;
    end if;

    if r.change = 'REVOKED' then
      execute format('grant %s on app_audit.%I to %I', r.privilege, r.table_name, r.grantee);
      v_granted := v_granted + 1;
    else
      execute format('revoke %s on app_audit.%I from %I', r.privilege, r.table_name, r.grantee);
      v_revoked := v_revoked + 1;
    end if;
  end loop;

  delete from app_audit.acl_restore_point
  where migration = '20260915090000_mfin_settlement_write_lockdown';

  raise notice '--- ACL reversed: % grant(s) restored, % withdrawn, % skipped ---', v_granted, v_revoked, v_skipped;
end $$;

-- Drop the restore point only when no other migration is using it.
-- ⚠️ Stage 2A's and Stage 2B's rows live in the same table. Dropping it while
--    either still has rows would destroy their ability to roll back.
do $$
declare v_rows int;
begin
  if to_regclass('app_audit.acl_restore_point') is null then return; end if;
  select count(*) into v_rows from app_audit.acl_restore_point;
  if v_rows = 0 then
    drop table app_audit.acl_restore_point;
    raise notice 'Restore point emptied and dropped.';
  else
    raise notice 'Restore point kept: % row(s) belong to another migration.', v_rows;
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Prove what this file must NOT have done.
-- ============================================================================
do $$
declare v_n int; v_state text;
begin
  select count(*) into v_n from pg_policies
  where schemaname = 'app_audit'
    and tablename in ('payment','payment_allocation','receipt','receipt_allocation');
  if v_n <> 12 then
    raise exception 'FAIL: Stage 2A''s 12 policies on the settlement tables now number %. This rollback must not touch them.', v_n;
  end if;

  -- RLS must still be on. A rollback that opens a table is not a rollback.
  select count(*) into v_n from pg_class cl join pg_namespace n on n.oid = cl.relnamespace
  where n.nspname = 'app_audit' and cl.relrowsecurity
    and cl.relname in ('payment','payment_allocation','receipt','receipt_allocation');
  if v_n <> 4 then
    raise exception 'FAIL: RLS is no longer enabled on all four settlement tables (%).', v_n;
  end if;

  -- ⚠️ Nothing outside this rollback's scope moved — compared against PART 0's
  --    photograph, so it holds whether or not Stage 2B is installed here.
  select
    (select count(*) from unnest(array[
        'fn_mfin_create_ar_invoice(jsonb, jsonb)',
        'fn_mfin_create_ap_invoice(jsonb, jsonb)',
        'fn_mfin_update_ar_invoice(uuid, jsonb)',
        'fn_mfin_update_ap_invoice(uuid, jsonb)']) as f
      where to_regprocedure('app_audit.' || f) is not null)
    || '/' ||
    (select count(*) from pg_class cl
       join pg_namespace n on n.oid = cl.relnamespace
       cross join lateral aclexplode(cl.relacl) a
       join pg_roles g on g.oid = a.grantee
      where n.nspname = 'app_audit'
        and cl.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line')
        and g.rolname = 'authenticated'
        and a.privilege_type in ('INSERT','UPDATE'))
  into v_state;

  if v_state <> (select stage2b_rpcs || '/' || invoice_write_grants from pg_temp.tmp_rb_before) then
    raise exception
      'FAIL: state outside this rollback''s scope changed. Stage 2B RPCs / invoice write grants were %, are now %. '
      'This file must touch neither.',
      (select stage2b_rpcs || '/' || invoice_write_grants from pg_temp.tmp_rb_before), v_state;
  end if;

  raise notice 'Stage 2A policies intact (12); RLS on (4); out-of-scope state unchanged (%).', v_state;
  raise notice 'Rolled back. Direct INSERT/UPDATE is REACHABLE AGAIN on the settlement tables.';
end $$;

commit;

notify pgrst, 'reload schema';

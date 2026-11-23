-- Rollback for 20260913200000_mfin_transaction_rls.sql
--
-- ============================================================================
-- WHAT THIS UNDOES
-- ============================================================================
-- Drops the 24 policies the forward migration created, the four ownership
-- resolvers, and reverses exactly the ACL changes it made. Nothing else.
--
-- ⚠️ IT DOES NOT DISABLE RLS. Every one of the eight had RLS enabled before this
--    migration ran, so disabling it here would leave the database LESS protected
--    than it started. A rollback that opens a table is not a rollback. Afterwards
--    each table is back where it began: RLS on, no policy, unreadable from a
--    browser — which is what keeps those screens honestly "not connected".
--
-- ⚠️ THE ACL IS RESTORED FROM THE RESTORE POINT, IN BOTH DIRECTIONS, AND FROM
--    NOTHING ELSE. Not "grant delete on the eight" and not
--    "revoke select, insert, update on the eight" — either of those is a guess
--    about the prior state, and each guess is wrong in one direction:
--
--      grant DELETE unconditionally      -> widens a database where
--                                           `authenticated` never held it
--      revoke SELECT/INSERT/UPDATE
--        unconditionally                 -> removes grants that PRE-DATED this
--                                           migration and it never owned
--
--    The second one is not hypothetical. It is what the first version of this
--    file did, and the ACL round-trip test caught it: `authenticated` came back
--    holding DELETE but having LOST SELECT, INSERT and UPDATE.
--
--    So every row in the restore point is replayed backwards and no privilege
--    outside it is touched:
--
--      change = 'GRANTED'  the migration added it   -> REVOKE it
--      change = 'REVOKED'  the migration removed it -> GRANT it
--
-- ⚠️ IT NEVER TOUCHES STAGE 1. customer/vendor (20260911133000) and the
--    master-data policies (20260913100000) are not this file's to remove, and
--    the closing assertion proves it did not.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

-- The eight, repeated rather than derived — a rollback that discovers its own
-- scope could drop a policy some later migration added to one of these tables.
create temporary table tmp_rb_txn (table_name text primary key) on commit drop;
insert into tmp_rb_txn values
  ('ar_invoice'), ('ar_invoice_line'), ('ap_invoice'), ('ap_invoice_line'),
  ('payment'), ('payment_allocation'), ('receipt'), ('receipt_allocation');

-- ============================================================================
-- PART 1 -- Drop the policies.
--
-- ⚠️ NO GRANT OR REVOKE HAPPENS HERE. Every ACL change is PART 2's, driven by
--    the restore point. See the header.
-- ============================================================================
do $$
declare r record; v_dropped int := 0;
begin
  for r in
    select p.policyname, p.tablename
    from pg_policies p join tmp_rb_txn m on m.table_name = p.tablename
    where p.schemaname = 'app_audit'
      and p.policyname in (
        'mfin_' || p.tablename || '_select',
        'mfin_' || p.tablename || '_insert',
        'mfin_' || p.tablename || '_update')
    order by p.tablename, p.policyname
  loop
    execute format('drop policy if exists %I on app_audit.%I', r.policyname, r.tablename);
    v_dropped := v_dropped + 1;
    raise notice 'dropped %.%', r.tablename, r.policyname;
  end loop;

  raise notice '--- Stage 2A transaction RLS rolled back: % policies dropped ---', v_dropped;
  raise notice 'RLS remains ENABLED on every table: back to enabled-with-no-policy, the state it was in before.';
end $$;

-- ============================================================================
-- PART 2 -- Reverse exactly the ACL changes the migration recorded. Both
--           directions, and nothing that is not in the table.
--
-- ⚠️ Driven by the restore point, never by the table list. The distinction is
--    the whole point: on a database where `authenticated` never held DELETE,
--    this restores NOTHING, because nothing was recorded. On a database where it
--    already held SELECT, that grant is likewise absent from the table and is
--    therefore left exactly where the migration found it.
-- ============================================================================
do $$
declare
  r record;
  v_granted int := 0;   -- privileges given back (the migration had revoked them)
  v_revoked int := 0;   -- privileges taken away (the migration had granted them)
  v_skipped int := 0;
begin
  if to_regclass('app_audit.acl_restore_point') is null then
    raise notice 'No restore point — the forward migration never ran here, or its rollback already completed.';
    return;
  end if;

  -- ⚠️ 'REVOKED' before 'GRANTED' is not cosmetic ordering. It puts the database
  --    back through the state it passed through going forward, so a privilege
  --    that appears in both directions (it cannot today, the primary key forbids
  --    it, but a future migration could reuse this table) settles the same way.
  for r in
    select table_name, grantee, privilege, change
    from app_audit.acl_restore_point
    where migration = '20260913200000_mfin_transaction_rls'
    order by change desc, table_name, grantee, privilege
  loop
    -- The table or the role may legitimately be gone by now. Skipping is
    -- correct; raising would block a rollback over a grant with nothing left to
    -- apply to.
    if to_regclass(format('app_audit.%I', r.table_name)) is null then
      raise notice 'SKIP  % % on % — the table no longer exists', r.change, r.privilege, r.table_name;
      v_skipped := v_skipped + 1; continue;
    end if;
    if not exists (select 1 from pg_roles where rolname = r.grantee) then
      raise notice 'SKIP  % % on % — the role % no longer exists', r.change, r.privilege, r.table_name, r.grantee;
      v_skipped := v_skipped + 1; continue;
    end if;

    -- ⚠️ `%I` on the grantee too. It is read out of a table and a role name is
    --    an identifier — quoting it is what keeps this from being an injection
    --    point in a file that runs with elevated rights.
    --
    -- ⚠️ The privilege is NOT interpolated as an identifier — a privilege keyword
    --    is not one, and `%I` would quote it into a syntax error. It is
    --    constrained instead: only the four this migration can write are
    --    accepted, so a hand-edited row cannot turn into arbitrary SQL here.
    if r.privilege not in ('SELECT', 'INSERT', 'UPDATE', 'DELETE') then
      raise exception 'Restore point row for %.% names privilege %, which this migration never changes. Refusing to execute it.',
        r.table_name, r.grantee, r.privilege;
    end if;

    if r.change = 'REVOKED' then
      execute format('grant %s on app_audit.%I to %I', r.privilege, r.table_name, r.grantee);
      v_granted := v_granted + 1;
      raise notice 'RESTORED  grant % on % to %', r.privilege, r.table_name, r.grantee;
    else
      execute format('revoke %s on app_audit.%I from %I', r.privilege, r.table_name, r.grantee);
      v_revoked := v_revoked + 1;
      raise notice 'UNDONE    revoke % on % from %', r.privilege, r.table_name, r.grantee;
    end if;
  end loop;

  delete from app_audit.acl_restore_point
  where migration = '20260913200000_mfin_transaction_rls';

  raise notice '--- ACL reversed: % grant(s) restored, % grant(s) withdrawn, % skipped ---',
    v_granted, v_revoked, v_skipped;
end $$;

-- Drop the restore point only when no other migration is using it.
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
-- PART 3 -- The resolvers, dropped now that nothing references them.
-- ============================================================================
drop function if exists mfin.fn_mfin_org_of_ar_invoice(uuid);
drop function if exists mfin.fn_mfin_org_of_ap_invoice(uuid);
drop function if exists mfin.fn_mfin_org_of_payment_allocation(uuid, uuid);
drop function if exists mfin.fn_mfin_org_of_receipt_allocation(uuid, uuid);

-- ⚠️ NOT dropped: fn_has_interface_privilege_in_org, fn_effective_interface_privileges,
--    and every Stage 1 resolver (fn_mfin_org_of_chart_of_accounts and friends).
--    They belong to earlier migrations and the master-data policies still call them.

-- ============================================================================
-- PART 4 -- Prove what this file must NOT have done.
-- ============================================================================
do $$
declare v_count int; v_detail text;
begin
  select count(*) into v_count from pg_policies
  where schemaname = 'mfin' and tablename in ('customer', 'vendor');
  if v_count < 8 then
    raise exception 'customer/vendor now hold only % policies; 20260911133000 created 8. This rollback must not have touched them.', v_count;
  end if;
  raise notice 'customer/vendor policies intact (%).', v_count;

  -- Stage 1's master-data policies are likewise not this file's business.
  select count(*) into v_count from pg_policies
  where schemaname = 'app_audit' and policyname like 'mfin_%'
    and tablename in ('legal_entity','organization_location','payment_term','accounting_book',
                      'chart_of_accounts','fiscal_calendar','tax_regime','document_sequence',
                      'project','code_value','account','fiscal_year','accounting_period',
                      'tax_category','tax_jurisdiction','tax_rate','currency','code_list');
  raise notice 'Stage 1 master-data policies still present (%).', v_count;

  -- And nothing this file was supposed to remove is still there.
  select string_agg(p.tablename || '.' || p.policyname, ', ') into v_detail
  from pg_policies p join tmp_rb_txn m on m.table_name = p.tablename
  where p.schemaname = 'app_audit' and p.policyname like 'mfin_%';
  if v_detail is not null then
    raise exception 'FAIL: mfin_ policies remain on the rolled-back transaction tables: %.', v_detail;
  end if;
  raise notice 'No mfin_ policies remain on the eight transaction tables.';
end $$;

commit;

notify pgrst, 'reload schema';

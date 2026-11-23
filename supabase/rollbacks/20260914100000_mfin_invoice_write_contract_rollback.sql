-- Rollback for 20260914100000_mfin_invoice_write_contract.sql
--
-- ============================================================================
-- ⚠️ THIS REOPENS DIRECT WRITES TO THE INVOICE TABLES.
-- ============================================================================
-- It drops the four RPCs and restores the direct INSERT/UPDATE grants they
-- replaced. Afterwards a client can once again write an invoice header with no
-- lines and totals of its own choosing, because Stage 2A's INSERT/UPDATE
-- policies permit exactly that -- they were never the thing stopping it.
--
-- It exists because every migration here has a counterpart and an emergency
-- needs a way back, NOT because running it is ever a routine choice.
--
-- ⚠️ THE ACL IS RESTORED FROM THE RESTORE POINT, IN BOTH DIRECTIONS, AND FROM
--    NOTHING ELSE. Not "grant insert, update on the four to authenticated" --
--    on a database where the grant never existed, that would leave things MORE
--    OPEN than they started. A rollback that widens access is not a rollback.
--
-- ⚠️ IT NEVER TOUCHES STAGE 2A. The twelve policies are not this file's to
--    remove, and the closing assertion proves it did not.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'REMOVING THE STAGE 2B WRITE CONTRACT.';
  raise warning 'Direct INSERT/UPDATE returns to `authenticated`, so a header with';
  raise warning 'no lines and client-chosen totals becomes writable again.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- Drop the RPCs and their internals.
-- ============================================================================
drop function if exists mfin.fn_mfin_create_ar_invoice(jsonb, jsonb);
drop function if exists mfin.fn_mfin_create_ap_invoice(jsonb, jsonb);
drop function if exists mfin.fn_mfin_update_ar_invoice(uuid, jsonb);
drop function if exists mfin.fn_mfin_update_ap_invoice(uuid, jsonb);
drop function if exists mfin.fn_mfin_issue_document_number(bigint, uuid, text, uuid);
drop function if exists mfin.fn_mfin_assert_tenant_fk(bigint, text, uuid);
drop function if exists mfin.fn_mfin_assert_payload_keys(jsonb, text[], text);

-- ⚠️ NOT dropped: fn_has_interface_privilege_in_org, fn_caller_organization_id,
--    fn_mfin_is_active_app_user, fn_mfin_org_of_* and every other Stage 1/2A
--    helper. They belong to earlier migrations and the live policies call them.

-- ============================================================================
-- PART 2 -- Drop the five unique indexes.
-- ============================================================================
drop index if exists mfin.ar_invoice_entity_number_uq;
drop index if exists mfin.ap_invoice_entity_vendor_number_uq;
drop index if exists mfin.ap_invoice_entity_internal_uq;
drop index if exists mfin.ar_invoice_line_number_uq;
drop index if exists mfin.ap_invoice_line_number_uq;

-- ============================================================================
-- PART 3 -- ⚠️ ap_invoice_line.line_purpose: restore NOT NULL *if the data
--            allows it*, and say so loudly when it does not.
--
-- The forward migration made it nullable and the RPC wrote NULLs. Restoring the
-- constraint over those rows is impossible without either deleting invoices or
-- inventing a value for them -- and inventing one is precisely what this whole
-- contract refused to do.
--
-- So: attempt it; on failure leave the column nullable, complete the rest of the
-- rollback, and tell the operator exactly what is left and why. An emergency
-- rollback that aborts halfway is worse than one that finishes and reports.
-- ============================================================================
do $$
declare v_nulls bigint;
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema='mfin' and table_name='ap_invoice_line'
                   and column_name='line_purpose') then
    raise notice 'ap_invoice_line.line_purpose does not exist here; nothing to restore.';
    return;
  end if;

  select count(*) into v_nulls from mfin.ap_invoice_line where line_purpose is null;

  if v_nulls = 0 then
    alter table mfin.ap_invoice_line alter column line_purpose set not null;
    raise notice 'ap_invoice_line.line_purpose: NOT NULL restored (no null rows).';
  else
    raise warning '';
    raise warning '⚠️ ap_invoice_line.line_purpose LEFT NULLABLE. % row(s) hold NULL.', v_nulls;
    raise warning '   Restoring NOT NULL would require deleting those AP invoice lines or inventing a';
    raise warning '   value for line_purpose -- and inventing one is what this contract existed to avoid.';
    raise warning '   Decide deliberately: either remove those rows, or accept the column as nullable.';
    raise warning '';
  end if;
end $$;

-- ⚠️ The DEFAULT is not restored. There was none before the forward migration
--    (confirmed live), so re-adding one would be inventing a value, not
--    restoring a state.

-- ============================================================================
-- PART 4 -- Reverse exactly the ACL changes this migration recorded.
-- ============================================================================
do $$
declare r record; v_granted int := 0; v_revoked int := 0; v_skipped int := 0;
begin
  if to_regclass('app_audit.acl_restore_point') is null then
    raise notice 'No restore point -- the forward migration never ran here, or its rollback already completed.';
    return;
  end if;

  -- 'REVOKED' before 'GRANTED': the database goes back through the state it
  -- passed through on the way forward.
  for r in
    select table_name, grantee, privilege, change
    from app_audit.acl_restore_point
    where migration = '20260914100000_mfin_invoice_write_contract'
    order by change desc, table_name, grantee, privilege
  loop
    if to_regclass(format('mfin.%I', r.table_name)) is null then
      raise notice 'SKIP  % % on % -- the table no longer exists', r.change, r.privilege, r.table_name;
      v_skipped := v_skipped + 1; continue;
    end if;
    if not exists (select 1 from pg_roles where rolname = r.grantee) then
      raise notice 'SKIP  % % on % -- the role % no longer exists', r.change, r.privilege, r.table_name, r.grantee;
      v_skipped := v_skipped + 1; continue;
    end if;

    -- ⚠️ The privilege is allow-listed rather than interpolated as an identifier:
    --    a privilege keyword is not one, `%I` would quote it into a syntax
    --    error, and leaving it raw in a file that runs with elevated rights
    --    would make a hand-edited row an injection point.
    if r.privilege not in ('SELECT','INSERT','UPDATE','DELETE') then
      raise exception 'Restore point row for %.% names privilege %, which this migration never changes. Refusing to execute it.',
        r.table_name, r.grantee, r.privilege;
    end if;

    if r.change = 'REVOKED' then
      execute format('grant %s on mfin.%I to %I', r.privilege, r.table_name, r.grantee);
      v_granted := v_granted + 1;
    else
      execute format('revoke %s on mfin.%I from %I', r.privilege, r.table_name, r.grantee);
      v_revoked := v_revoked + 1;
    end if;
  end loop;

  delete from app_audit.acl_restore_point
  where migration = '20260914100000_mfin_invoice_write_contract';

  raise notice '--- ACL reversed: % grant(s) restored, % withdrawn, % skipped ---', v_granted, v_revoked, v_skipped;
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
-- PART 5 -- Prove what this file must NOT have done.
-- ============================================================================
do $$
declare v_n int;
begin
  select count(*) into v_n from pg_policies
  where schemaname = 'mfin'
    and tablename in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');
  if v_n <> 12 then
    raise exception 'FAIL: Stage 2A''s 12 policies on the invoice tables now number %. This rollback must not touch them.', v_n;
  end if;
  raise notice 'Stage 2A policies intact (12).';

  -- RLS must still be on. A rollback that opens a table is not a rollback.
  select count(*) into v_n from pg_class c join pg_namespace n on n.oid = c.relnamespace
  where n.nspname = 'mfin' and c.relrowsecurity
    and c.relname in ('ar_invoice','ar_invoice_line','ap_invoice','ap_invoice_line');
  if v_n <> 4 then
    raise exception 'FAIL: RLS is no longer enabled on all four invoice tables (%).', v_n;
  end if;

  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint, text[], text)') is null then
    raise exception 'FAIL: a Stage 1 helper was dropped. It belongs to an earlier migration.';
  end if;

  raise notice 'Rolled back. Direct INSERT/UPDATE is REACHABLE AGAIN on the invoice tables.';
end $$;

commit;

notify pgrst, 'reload schema';

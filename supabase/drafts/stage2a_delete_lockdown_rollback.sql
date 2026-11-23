-- Stage 2A — DRAFT COMPONENT: rollback for the DELETE lockdown.
--
-- ⚠️ NOT A MIGRATION ROLLBACK YET. Folds into
--    `rollbacks/2026…_mfin_transaction_rls_rollback.sql` once the audit lands.
--
-- ============================================================================
-- ⚠️ IT RESTORES EXACTLY WHAT WAS REMOVED, AND NOTHING ELSE.
-- ============================================================================
-- Not "grant DELETE on the eight tables to authenticated". That would be a
-- different and worse thing: on a table where `authenticated` never had DELETE,
-- it would leave the database MORE open than before the migration ran — a
-- rollback that widens access is not a rollback.
--
-- The forward migration recorded each grant it actually revoked in
-- `mfin_delete_grant_restore_point`. This file replays precisely those rows,
-- empties them, and drops the table when nothing else is using it.
--
-- Idempotent: re-running after a successful rollback restores nothing, because
-- there is nothing left recorded.

begin;

do $$
declare
  r record;
  v_restored int := 0;
  v_missing  int := 0;
begin
  if to_regclass('druthion_test.mfin_delete_grant_restore_point') is null then
    raise notice 'No restore point exists — the forward migration never ran here, or its rollback already completed. Nothing to restore.';
    return;
  end if;

  for r in
    select table_name, grantee
    from druthion_test.mfin_delete_grant_restore_point
    where migration = '20260913_stage2a_transaction_rls'
    order by table_name, grantee
  loop
    -- ⚠️ The table may legitimately be gone by now (a later migration dropped or
    --    renamed it). Skipping is correct; raising would block a rollback over a
    --    grant that has nothing left to apply to.
    if to_regclass(format('druthion_test.%I', r.table_name)) is null then
      raise notice 'SKIP  %.% — the table no longer exists', r.table_name, r.grantee;
      v_missing := v_missing + 1;
      continue;
    end if;
    -- Likewise the role.
    if not exists (select 1 from pg_roles where rolname = r.grantee) then
      raise notice 'SKIP  %.% — the role no longer exists', r.table_name, r.grantee;
      v_missing := v_missing + 1;
      continue;
    end if;

    -- ⚠️ `%I` on the grantee too. It is read out of a table, and a role name is
    --    an identifier — quoting it is what keeps this from being an injection
    --    point in a file that runs as a superuser.
    execute format('grant delete on druthion_test.%I to %I', r.table_name, r.grantee);
    v_restored := v_restored + 1;
    raise notice 'RESTORED delete on % to %', r.table_name, r.grantee;
  end loop;

  delete from druthion_test.mfin_delete_grant_restore_point
  where migration = '20260913_stage2a_transaction_rls';

  raise notice '--- % DELETE grant(s) restored, % skipped ---', v_restored, v_missing;
end $$;

-- Drop the restore point only when no other migration is using it.
do $$
declare v_rows int;
begin
  if to_regclass('druthion_test.mfin_delete_grant_restore_point') is null then return; end if;
  select count(*) into v_rows from druthion_test.mfin_delete_grant_restore_point;
  if v_rows = 0 then
    drop table druthion_test.mfin_delete_grant_restore_point;
    raise notice 'Restore point emptied and dropped.';
  else
    raise notice 'Restore point kept: % row(s) belong to another migration.', v_rows;
  end if;
end $$;

commit;

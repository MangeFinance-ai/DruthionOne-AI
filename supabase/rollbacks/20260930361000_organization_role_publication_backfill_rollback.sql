-- Rollback for 20260930361000_organization_role_publication_backfill.sql.
--
-- WHAT THIS REVERSES: exactly the admin.organization_role rows that migration touched, listed in
-- admin.organization_role_publication_backfill_log -- and only those, and only if each one is still
-- exactly as the backfill left it:
--   * an 'enabled' (freshly inserted) row is DELETED, but only if it has not been updated since
--     (updated_at IS NULL or <= backfilled_at) AND no active admin.user_role grant now depends on
--     it -- deleting an enablement that something has since actually used would silently look like
--     access being revoked, which this rollback never does as a side effect;
--   * a 'reactivated' row is set back to status = false, under the same two conditions.
-- A row that fails either condition is KEPT, reported in a NOTICE, and its log row stays -- so the
-- record of how it was derived survives and nothing here silently takes access away from an
-- organization that has since come to depend on it.
--
-- IRREVERSIBLE / NOT REVERSED:
--   L1. A KEPT ROW STAYS ENABLED. It is in real use now; disabling it would break something a human
--       or another process did after the backfill. Review the NOTICE list.
--   L2. THE LOG TABLE IS DROPPED ONLY WHEN IT IS EMPTY. With kept rows it stays, same convention as
--       wfo.wfo_employee_backfill_log (20260930310000).
--
-- Safe to run when the migration was never applied: nothing exists, every step is guarded.

begin;

do $$
declare
  r record;
  v_deleted int := 0;
  v_reverted int := 0;
  v_kept int := 0;
  v_gone int := 0;
begin
  if to_regclass('admin.organization_role_publication_backfill_log') is null then
    raise notice 'Rollback 20260930361000: the backfill log does not exist; nothing to remove.';
    return;
  end if;

  for r in select log_id, organization_id, role_id, action, backfilled_at from admin.organization_role_publication_backfill_log order by backfilled_at, log_id loop
    if not exists (select 1 from admin.organization_role where organization_id = r.organization_id and role_id = r.role_id) then
      delete from admin.organization_role_publication_backfill_log where log_id = r.log_id;
      v_gone := v_gone + 1;
      continue;
    end if;

    -- Touched since the backfill (an operator re-toggled it), or now actually depended on by an
    -- active grant: keep it, never silently revoke.
    if exists (
      select 1 from admin.organization_role oro
      where oro.organization_id = r.organization_id and oro.role_id = r.role_id
        and oro.updated_at is not null and oro.updated_at > r.backfilled_at
    ) or exists (
      select 1 from admin.user_role ur
      where ur.organization_id = r.organization_id and ur.role_id = r.role_id and ur.status = true
    ) then
      raise notice 'Rollback 20260930361000: KEPT organization_role (org %, role %): modified since the backfill or now in active use.', r.organization_id, r.role_id;
      v_kept := v_kept + 1;
      continue;
    end if;

    if r.action = 'enabled' then
      delete from admin.organization_role where organization_id = r.organization_id and role_id = r.role_id;
      v_deleted := v_deleted + 1;
    else -- 'reactivated'
      update admin.organization_role set status = false, updated_at = now()
      where organization_id = r.organization_id and role_id = r.role_id;
      v_reverted := v_reverted + 1;
    end if;

    delete from admin.organization_role_publication_backfill_log where log_id = r.log_id;
  end loop;

  raise notice 'Rollback 20260930361000: % deleted, % reverted to disabled, % kept (still in use), % already gone.', v_deleted, v_reverted, v_kept, v_gone;

  if (select count(*) from admin.organization_role_publication_backfill_log) = 0 then
    drop table admin.organization_role_publication_backfill_log;
  else
    raise notice 'Rollback 20260930361000: admin.organization_role_publication_backfill_log is kept: it still records the rows that were kept.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

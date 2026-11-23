-- Rollback for 20260916100000_organization_display_order.sql
--
-- ============================================================================
-- ⚠️ THIS ROLLBACK DROPS organization.display_order AND EVERY VALUE IN IT.
--    Manual sibling ordering is not recoverable afterwards -- a re-apply of the
--    forward migration recomputes it from name order, which will not match
--    whatever ordering users had set with Move Up / Move Down in the meantime.
-- ============================================================================
--
-- Drops fn_move_organization_sibling, both partial unique indexes, the positivity
-- check constraint, and finally the column itself.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'DROPPING organization.display_order AND ALL ITS VALUES.';
  raise warning 'Move Up / Move Down will stop working; the Organization Hub tree';
  raise warning 'falls back to whatever secondary sort the frontend uses without it.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- Reordering RPC.
-- ============================================================================
drop function if exists admin.fn_move_organization_sibling(bigint, text);

-- ============================================================================
-- PART 2 -- Uniqueness indexes.
-- ============================================================================
drop index if exists admin.uq_organization_root_display_order;
drop index if exists admin.uq_organization_child_display_order;

-- ============================================================================
-- PART 3 -- Column (and its check constraint, dropped automatically with it).
-- ============================================================================
alter table admin.organization drop column if exists display_order;

-- ============================================================================
-- PART 4 -- Prove the revert landed.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_move_organization_sibling(bigint, text)') is not null then
    raise exception 'FAIL: fn_move_organization_sibling(bigint, text) still exists.';
  end if;
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'organization' and column_name = 'display_order'
  ) then
    raise exception 'FAIL: organization.display_order still exists.';
  end if;

  raise notice 'Rolled back. organization.display_order, its indexes, and fn_move_organization_sibling are gone.';
end $$;

commit;

notify pgrst, 'reload schema';

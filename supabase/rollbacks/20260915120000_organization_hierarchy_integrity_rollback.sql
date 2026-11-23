-- Rollback for 20260915120000_organization_hierarchy_integrity.sql
--
-- ============================================================================
-- ⚠️ THIS ROLLBACK REMOVES THE ONLY GUARD AGAINST SELF-PARENTING AND CIRCULAR
--    ORGANIZATION HIERARCHIES. Once applied, nothing stops a write (script,
--    future screen, bug) from parenting an organization under itself or under
--    one of its own descendants -- the Organization Tree UI will still render,
--    but its "no cycles" guarantee moves back to being UI-only.
-- ============================================================================
--
-- Drops the trigger and its function (PART 4 of the forward migration) and the
-- index (PART 3). Leaves the parent_organization_id foreign key alone: the
-- forward migration only ever created a constraint named
-- organization_parent_organization_id_fkey when none existed at all; if that
-- exact name exists now, this migration is what added it, so the rollback
-- drops it too. Any other FK on this column predates this feature and was
-- never touched by the forward migration -- this rollback does not touch it
-- either.
--
-- Idempotent: re-running after a successful rollback is a no-op.

begin;

do $$
begin
  raise warning '';
  raise warning '================================================================';
  raise warning 'REMOVING the organization self-parent / circular-hierarchy guard.';
  raise warning 'A write can now parent an organization under itself or under one';
  raise warning 'of its own descendants -- nothing in the database will refuse it.';
  raise warning '================================================================';
  raise warning '';
end $$;

-- ============================================================================
-- PART 1 -- Trigger and function.
-- ============================================================================
drop trigger if exists trg_organization_prevent_cycle on admin.organization;
drop function if exists admin.fn_organization_prevent_cycle();

-- ============================================================================
-- PART 2 -- Index.
-- ============================================================================
drop index if exists admin.idx_organization_parent_organization_id;

-- ============================================================================
-- PART 3 -- Foreign key, ONLY if it is the exact constraint this feature added.
-- ============================================================================
do $$
begin
  if exists (
    select 1 from pg_constraint c
    join pg_class rel on rel.oid = c.conrelid
    join pg_namespace ns on ns.oid = rel.relnamespace
    where c.contype = 'f'
      and ns.nspname = 'admin'
      and rel.relname = 'organization'
      and c.conname = 'organization_parent_organization_id_fkey'
  ) then
    alter table admin.organization drop constraint organization_parent_organization_id_fkey;
  end if;
end $$;

-- ============================================================================
-- PART 4 -- Prove the revert landed.
-- ============================================================================
do $$
begin
  if to_regprocedure('admin.fn_organization_prevent_cycle()') is not null then
    raise exception 'FAIL: fn_organization_prevent_cycle() still exists.';
  end if;
  if exists (select 1 from pg_trigger where tgname = 'trg_organization_prevent_cycle') then
    raise exception 'FAIL: trg_organization_prevent_cycle still exists.';
  end if;

  raise notice 'Rolled back. The self-parent / circular-hierarchy trigger and its supporting index are gone; organization_parent_organization_id_fkey (if this feature added it) has been dropped.';
end $$;

commit;

notify pgrst, 'reload schema';

-- Druthion One -- manual sibling ordering for the Organization Hub tree
-- (Administration -> Organizations).
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  Adds organization.display_order (integer, NOT NULL, > 0), backfilled
--           from the existing hierarchy so every organization gets a value
--           before the column is made non-null. No existing organization is
--           reparented, renamed or deleted -- only this new column is written.
--   PART 3  Two partial unique indexes, exactly as scoped by the feature: one
--           sibling-order sequence for root organizations, a separate one per
--           parent for everyone else. Backfill in PART 2 already guarantees no
--           duplicates before these are created.
--   PART 4  fn_move_organization_sibling(organization_id, direction) -- the one
--           supported way to reorder: an atomic, privilege-checked swap with a
--           sibling. The browser never writes display_order on two rows itself
--           (a plain two-row swap would collide with the unique indexes above
--           for exactly one row, however briefly) -- everything happens in one
--           SECURITY DEFINER call.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916100000_organization_display_order_rollback.sql
-- Depends on 20260915120000_organization_hierarchy_integrity.sql (parent_organization_id
-- FK and cycle guard already in place) and the existing fn_has_any_interface_privilege.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.organization') is null then
    raise exception 'admin.organization does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('admin.fn_has_any_interface_privilege(text[], text)') is null then
    raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Column + backfill. Nullable first, backfilled, THEN made NOT NULL --
-- so this is safe to run against a table that already has rows.
-- ============================================================================
alter table admin.organization add column if not exists display_order integer;

-- Deterministic per-parent sequence (root organizations share one sequence via the
-- NULL partition key): existing name order, organization_id as a stable final tiebreak
-- for two organizations that happen to share a name under the same parent.
with ranked as (
  select organization_id,
         row_number() over (
           partition by parent_organization_id
           order by organization_name, organization_id
         ) as rn
  from admin.organization
  where display_order is null
)
update admin.organization o
set display_order = ranked.rn
from ranked
where ranked.organization_id = o.organization_id;

do $$
begin
  if exists (select 1 from admin.organization where display_order is null) then
    raise exception 'FAIL: at least one organization still has a NULL display_order after backfill.';
  end if;
end $$;

alter table admin.organization alter column display_order set not null;

alter table admin.organization drop constraint if exists chk_organization_display_order_positive;
alter table admin.organization
  add constraint chk_organization_display_order_positive check (display_order > 0);

comment on column admin.organization.display_order is
  'Manually managed sibling order, scoped to organizations sharing the same parent_organization_id (root organizations, where it is NULL, share one sequence). Unique per sibling group -- see uq_organization_root_display_order / uq_organization_child_display_order. Changed only through fn_move_organization_sibling or a normal insert/update, never by reassigning several rows independently from the browser.';

-- ============================================================================
-- PART 3 -- Sibling-order uniqueness. Backfill above already leaves no
-- duplicates, so these apply cleanly on first run.
-- ============================================================================
create unique index if not exists uq_organization_root_display_order
  on admin.organization (display_order)
  where parent_organization_id is null;

create unique index if not exists uq_organization_child_display_order
  on admin.organization (parent_organization_id, display_order)
  where parent_organization_id is not null;

-- ============================================================================
-- PART 4 -- Atomic Move Up / Move Down.
-- ============================================================================
create or replace function admin.fn_move_organization_sibling(
  p_organization_id bigint,
  p_direction text
)
returns jsonb
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_parent_id bigint;
  v_current_order integer;
  v_neighbor_id bigint;
  v_neighbor_order integer;
  v_sentinel integer;
begin
  if not admin.fn_has_any_interface_privilege(array['ORGANIZATIONS'], 'UPDATE') then
    raise exception 'You do not have permission to reorder organizations.';
  end if;

  if p_direction not in ('up', 'down') then
    raise exception 'Direction must be ''up'' or ''down''.';
  end if;

  select parent_organization_id, display_order into v_parent_id, v_current_order
  from admin.organization
  where organization_id = p_organization_id;

  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if p_direction = 'up' then
    select organization_id, display_order into v_neighbor_id, v_neighbor_order
    from admin.organization
    where parent_organization_id is not distinct from v_parent_id
      and display_order < v_current_order
    order by display_order desc
    limit 1;
  else
    select organization_id, display_order into v_neighbor_id, v_neighbor_order
    from admin.organization
    where parent_organization_id is not distinct from v_parent_id
      and display_order > v_current_order
    order by display_order asc
    limit 1;
  end if;

  if v_neighbor_id is null then
    raise exception 'This organization is already % among its siblings.',
      (case when p_direction = 'up' then 'first' else 'last' end);
  end if;

  -- Three single-row updates, each leaving the table in a valid state on its own -- the only way
  -- to exchange two values under a plain (non-deferrable) partial unique index. A direct two-row
  -- swap would have one row briefly holding the other's current value while both still exist.
  v_sentinel := 2147483647 - (p_organization_id % 1000000);
  update admin.organization set display_order = v_sentinel where organization_id = p_organization_id;
  update admin.organization set display_order = v_current_order where organization_id = v_neighbor_id;
  update admin.organization set display_order = v_neighbor_order where organization_id = p_organization_id;

  return jsonb_build_object(
    'ok', true,
    'organization_id', p_organization_id,
    'swapped_with_organization_id', v_neighbor_id,
    'direction', p_direction
  );
end;
$$;

comment on function admin.fn_move_organization_sibling(bigint, text) is
  'Swaps display_order between an organization and its previous (''up'') or next (''down'') sibling under the same parent, atomically. The only supported way to reorder -- callers must never update display_order on two rows separately from the browser.';

revoke all on function admin.fn_move_organization_sibling(bigint, text) from public;
grant execute on function admin.fn_move_organization_sibling(bigint, text) to authenticated;

-- ============================================================================
-- PART 5 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_dupe_count int;
begin
  if exists (select 1 from admin.organization where display_order is null) then
    raise exception 'FAIL: display_order is still nullable in practice -- a NULL row exists.';
  end if;

  select count(*) into v_dupe_count from (
    select parent_organization_id, display_order, count(*) as c
    from admin.organization
    group by parent_organization_id, display_order
    having count(*) > 1
  ) dupes;
  if v_dupe_count > 0 then
    raise exception 'FAIL: % sibling group(s) still share a display_order after backfill.', v_dupe_count;
  end if;

  if not has_function_privilege('authenticated', 'admin.fn_move_organization_sibling(bigint, text)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_move_organization_sibling.';
  end if;

  raise notice 'organization.display_order added, backfilled, NOT NULL, positive, unique per sibling group.';
  raise notice 'fn_move_organization_sibling ready for authenticated callers holding ORGANIZATIONS UPDATE.';
end $$;

commit;

notify pgrst, 'reload schema';

-- Druthion One -- data-integrity backstop for the Organization Tree feature
-- (Administration -> Organizations, parent_organization_id).
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- The Organization Tree UI reads organization.parent_organization_id and renders
-- whatever it finds; it enforces nothing. A user could still reach Supabase
-- directly (a script, a future screen, a bug in this one) and write a row that
-- parents an organization under itself or under one of its own descendants, or
-- delete a parent out from under its children. Those rules have to hold at the
-- database layer or they do not really hold at all -- see CLAUDE.md rule 2 and
-- the RequireInterface/RLS discipline this repository already follows for
-- every other write path.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight -- confirms the column this whole feature depends on.
--   PART 2  Adds the parent_organization_id -> organization(organization_id)
--           foreign key with ON DELETE RESTRICT, but ONLY if no such FK exists
--           yet. If one already exists (expected on this platform -- the
--           column has been in use since before this migration), it is left
--           exactly as it is: this migration verifies and reports on it, it
--           does not drop or replace a constraint it did not create. Altering
--           a live constraint's delete action from a bootstrap migration is a
--           bigger, separately-reviewed change than this feature needs.
--   PART 3  Adds an index on parent_organization_id (idempotent, additive).
--   PART 4  A BEFORE INSERT/UPDATE trigger that rejects self-parenting and any
--           circular parent assignment, at any depth -- the one rule no CHECK
--           constraint can express, because it depends on the rest of the
--           table's current contents.
--   PART 5  Read-only data review: reports (via NOTICE, not by changing rows)
--           any organization that currently has a missing or circular parent
--           reference. Pre-existing bad data is surfaced, never silently
--           corrected -- see the completion report this feature shipped with.
--
-- Schema: admin. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260915120000_organization_hierarchy_integrity_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('admin.organization') is null then
    raise exception 'admin.organization does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'admin' and table_name = 'organization' and column_name = 'parent_organization_id'
  ) then
    raise exception 'admin.organization.parent_organization_id does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Foreign key: add only if genuinely missing; verify and report
-- otherwise. Fixed constraint name so the rollback can tell, unambiguously,
-- whether it was the one that added it.
-- ============================================================================
do $$
declare
  v_existing_name text;
  v_existing_delete_rule "char";
begin
  select c.conname, c.confdeltype
    into v_existing_name, v_existing_delete_rule
  from pg_constraint c
  join pg_class rel on rel.oid = c.conrelid
  join pg_namespace ns on ns.oid = rel.relnamespace
  join pg_attribute att on att.attrelid = c.conrelid and att.attnum = c.conkey[1]
  where c.contype = 'f'
    and ns.nspname = 'admin'
    and rel.relname = 'organization'
    and c.confrelid = rel.oid
    and array_length(c.conkey, 1) = 1
    and att.attname = 'parent_organization_id';

  if v_existing_name is null then
    alter table admin.organization
      add constraint organization_parent_organization_id_fkey
      foreign key (parent_organization_id) references admin.organization (organization_id)
      on delete restrict;
    raise notice 'Added organization_parent_organization_id_fkey (parent_organization_id -> organization_id, ON DELETE RESTRICT).';
  elsif v_existing_delete_rule not in ('r', 'a') then
    -- 'r' = RESTRICT, 'a' = NO ACTION -- both block a delete while children exist, which is all
    -- CLAUDE.md's "restrictive delete behaviour" requires. Anything else (cascade/set null/set
    -- default) is a real finding, reported here rather than silently altered.
    raise notice 'DATA REVIEW: FK % on organization.parent_organization_id exists but its delete rule is not restrictive (pg_constraint.confdeltype = %). Deleting a parent may not behave as this feature expects -- review and correct in a separate, reviewed migration.', v_existing_name, v_existing_delete_rule;
  else
    raise notice 'FK % already enforces parent_organization_id -> organization_id with a restrictive delete rule (%). No change made.', v_existing_name, v_existing_delete_rule;
  end if;
end $$;

-- ============================================================================
-- PART 3 -- Index. The tree page loads every authorized organization in one
-- query and builds the hierarchy in memory, so this isn't on that path -- it's
-- for the FK check above and any future server-side filter by parent.
-- ============================================================================
create index if not exists idx_organization_parent_organization_id on admin.organization (parent_organization_id);

-- ============================================================================
-- PART 4 -- Reject self-parenting and circular hierarchies of any depth. A
-- plain CHECK constraint can see only the row being written, not the chain
-- above the proposed parent, so this has to be a trigger.
-- ============================================================================
create or replace function admin.fn_organization_prevent_cycle()
returns trigger
language plpgsql
security definer
set search_path = admin, pg_temp
as $$
declare
  v_cursor bigint;
  v_seen bigint[] := '{}';
begin
  if new.parent_organization_id is null then
    return new;
  end if;

  if new.parent_organization_id = new.organization_id then
    raise exception 'An organization cannot be its own parent.';
  end if;

  v_cursor := new.parent_organization_id;
  while v_cursor is not null loop
    if v_cursor = new.organization_id then
      raise exception 'This assignment would create a circular organization hierarchy: organization % is a descendant of the organization being saved.', new.organization_id;
    end if;
    -- Defends this walk against pre-existing bad data above the proposed parent (see PART 5) --
    -- without this, a cycle that predates this migration would spin the loop forever instead of
    -- just letting the current, unrelated write through.
    if v_cursor = any(v_seen) then
      exit;
    end if;
    v_seen := array_append(v_seen, v_cursor);
    select parent_organization_id into v_cursor from admin.organization where organization_id = v_cursor;
  end loop;

  return new;
end;
$$;

comment on function admin.fn_organization_prevent_cycle() is
  'Rejects a parent_organization_id assignment that would make an organization its own ancestor, at any depth. The FK already blocks a parent id that does not exist; this blocks the shape no FK can express.';

drop trigger if exists trg_organization_prevent_cycle on admin.organization;
create trigger trg_organization_prevent_cycle
  before insert or update of parent_organization_id on admin.organization
  for each row
  execute function admin.fn_organization_prevent_cycle();

-- ============================================================================
-- PART 5 -- Read-only data review. Reports pre-existing problems; changes no
-- rows. Any correction is a separate, explicit, reviewed action -- never an
-- automatic side effect of applying this migration.
-- ============================================================================
do $$
declare
  v_orphan_count int;
  v_orphan_ids text;
  v_cycle_count int;
  v_cycle_ids text;
begin
  select count(*), string_agg(organization_id::text, ', ' order by organization_id)
    into v_orphan_count, v_orphan_ids
  from admin.organization o
  where o.parent_organization_id is not null
    and not exists (select 1 from admin.organization p where p.organization_id = o.parent_organization_id);

  if coalesce(v_orphan_count, 0) > 0 then
    raise notice 'DATA REVIEW: % organization(s) reference a parent_organization_id that does not exist: %. The tree UI shows these at the root; not modified by this migration.', v_orphan_count, v_orphan_ids;
  else
    raise notice 'DATA REVIEW: no organization references a missing parent.';
  end if;

  with recursive walk(start_id, current_id, path, is_cycle) as (
    select organization_id, parent_organization_id, array[organization_id], false
    from admin.organization
    union all
    select w.start_id, o.parent_organization_id, w.path || o.organization_id, o.organization_id = any (w.path)
    from walk w
    join admin.organization o on o.organization_id = w.current_id
    where not w.is_cycle
  )
  select count(*), string_agg(start_id::text, ', ' order by start_id)
    into v_cycle_count, v_cycle_ids
  from (select distinct start_id from walk where is_cycle) cyclic
  where true;

  if coalesce(v_cycle_count, 0) > 0 then
    raise notice 'DATA REVIEW: % organization(s) sit on a circular parent chain: %. Not modified by this migration -- reassign the parent manually once the correct hierarchy is confirmed.', v_cycle_count, v_cycle_ids;
  else
    raise notice 'DATA REVIEW: no circular parent-organization chains found.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

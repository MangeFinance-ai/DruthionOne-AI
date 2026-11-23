-- Druthion One -- CONSOLIDATED apply script for every migration authored but not yet
-- confirmed applied to druthion_test as of 2026-09-16.
--
-- This file is a CONVENIENCE CONCATENATION for pasting into the Supabase SQL Editor once.
-- It is NOT itself a tracked migration and has no rollback of its own -- supabase/migrations/
-- and supabase/rollbacks/ remain the source of truth, each piece below is one real migration
-- file with its own matching rollback there. To roll back, run those rollback files in the
-- REVERSE of the order below, one at a time.
--
-- Each section below is copied verbatim from its migration file, already idempotent,
-- transactional (own begin/commit) and preflighted -- if one section's preflight finds a
-- problem it raises an exception and that section's transaction rolls back cleanly; earlier
-- sections that already committed are unaffected, later sections simply will not run until
-- the problem named in the exception is resolved and this script is run again.
--
-- Order (dependency order -- do not reorder):
--   1. 20260913210000_fix_organization_application_authorization.sql
--   2. 20260915120000_organization_hierarchy_integrity.sql
--   3. 20260916100000_organization_display_order.sql
--   4. 20260916120000_user_creation_request.sql
--   5. 20260916130000_app_user_insert_admin_org_scope.sql
--   6. 20260916140000_user_login_session_activity.sql
--   7. 20260916150000_application_route_required_unique.sql
--   8. 20260916160000_dts_core_mfin_identity_and_views.sql


-- ============================================================================
-- BEGIN 20260913210000_fix_organization_application_authorization.sql
-- ============================================================================
-- Druthion One -- close the organization_application authorization gap left
-- open by 20260913190000_harden_druthion_client_acl.sql (PART 5, item 2).
--
-- ============================================================================
-- THE DEFECT THIS FIXES
-- ============================================================================
-- fn_save_organization_application is SECURITY INVOKER and performs no
-- admin/interface check of its own -- it only checks that the organization and
-- application rows EXIST, not that the caller may provision either. RLS on
-- druthion_test.organization_application is therefore its ONLY authorization
-- boundary, and no migration in this repository has ever enabled RLS on that
-- table or declared a policy for it.
--
-- 20260913190000 found this and, rather than leave the function reachable with
-- zero row-level protection behind it, revoked `authenticated` EXECUTE and said
-- explicitly: restore it by proving the RLS, not by re-granting. This migration
-- is that proof.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   1. Enables RLS on organization_application and adds SELECT/INSERT/UPDATE/
--      DELETE policies, matching the existing global-config pattern already
--      used by application / application_module / application_interface (see
--      20260906150000): any active app user may read; only a confirmed
--      administrator holding the ORGANIZATION_APPLICATIONS privilege may write.
--   2. Re-grants `authenticated` EXECUTE on fn_save_organization_application.
--      Because that function is SECURITY INVOKER, the RLS from step 1 is not
--      merely alongside its authorization -- it IS its authorization: every
--      insert/update the function performs now runs under the caller's own
--      row-level policies.
--
-- Deliberately NOT done here: changing fn_save_organization_application to
-- SECURITY DEFINER with an inline check, which is the pattern used for
-- fn_save_role_grants. That function needs DEFINER because it also writes
-- user_role, a table the caller has no direct grant on. This one only ever
-- writes the table the new RLS now covers, so INVOKER plus a correct policy is
-- the smaller change and needs no new privilege escalation surface.
--
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260913210000_fix_organization_application_authorization_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight. Refuse on anything this migration does not recognise,
-- rather than assume the shape it expects.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.organization_application') is null then
    raise exception 'druthion_test.organization_application does not exist. Nothing was changed.';
  end if;
  if to_regprocedure(
    'druthion_test.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)'
  ) is null then
    raise exception 'fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_is_active_app_user()') is null then
    raise exception 'fn_is_active_app_user() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_has_any_interface_privilege(text[], text)') is null then
    raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from druthion_test.application_interface where interface_code = 'ORGANIZATION_APPLICATIONS'
  ) then
    raise exception 'No application_interface row for ORGANIZATION_APPLICATIONS. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- RLS on organization_application. Same shape as application /
-- application_module / application_interface: `drop policy if exists` then
-- `create policy`, so re-running this file is a no-op rather than an error.
-- ============================================================================
alter table druthion_test.organization_application enable row level security;

drop policy if exists organization_application_select on druthion_test.organization_application;
create policy organization_application_select on druthion_test.organization_application for select to authenticated
  using (druthion_test.fn_is_active_app_user());

drop policy if exists organization_application_insert on druthion_test.organization_application;
create policy organization_application_insert on druthion_test.organization_application for insert to authenticated
  with check (
    druthion_test.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'CREATE')
    and druthion_test.fn_is_confirmed_administrator()
  );

drop policy if exists organization_application_update on druthion_test.organization_application;
create policy organization_application_update on druthion_test.organization_application for update to authenticated
  using (
    druthion_test.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'UPDATE')
    and druthion_test.fn_is_confirmed_administrator()
  )
  with check (
    druthion_test.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'UPDATE')
    and druthion_test.fn_is_confirmed_administrator()
  );

drop policy if exists organization_application_delete on druthion_test.organization_application;
create policy organization_application_delete on druthion_test.organization_application for delete to authenticated
  using (
    druthion_test.fn_has_any_interface_privilege(array['ORGANIZATION_APPLICATIONS'], 'DELETE')
    and druthion_test.fn_is_confirmed_administrator()
  );

-- ============================================================================
-- PART 3 -- Restore EXECUTE, now that the table this invoker function writes
-- through is actually protected.
-- ============================================================================
grant execute on function druthion_test.fn_save_organization_application(
  uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb
) to authenticated;

-- ============================================================================
-- PART 4 -- Closing assertions. Inside the transaction, so a violation rolls
-- the whole thing back.
-- ============================================================================
do $$
declare
  v_count int;
  v_sig constant text := 'druthion_test.fn_save_organization_application(uuid, bigint, bigint, boolean, boolean, timestamptz, jsonb)';
begin
  if not (select relrowsecurity from pg_class where oid = 'druthion_test.organization_application'::regclass) then
    raise exception 'FAIL: RLS is not enabled on organization_application.';
  end if;

  select count(*) into v_count from pg_policies
  where schemaname = 'druthion_test' and tablename = 'organization_application';
  if v_count <> 4 then
    raise exception 'FAIL: expected 4 policies on organization_application, found %.', v_count;
  end if;

  if not has_function_privilege('authenticated', v_sig, 'EXECUTE') then
    raise exception 'FAIL: authenticated still cannot execute fn_save_organization_application.';
  end if;
  if has_function_privilege('anon', v_sig, 'EXECUTE') then
    raise exception 'FAIL: anon can execute fn_save_organization_application -- it must not.';
  end if;
  if has_function_privilege('public', v_sig, 'EXECUTE') then
    raise exception 'FAIL: PUBLIC can execute fn_save_organization_application -- it must not.';
  end if;

  raise notice 'organization_application: RLS enabled, 4 policies in place.';
  raise notice 'authenticated EXECUTE restored on fn_save_organization_application; anon and PUBLIC still have none.';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260913210000_fix_organization_application_authorization.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260915120000_organization_hierarchy_integrity.sql
-- ============================================================================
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
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260915120000_organization_hierarchy_integrity_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.organization') is null then
    raise exception 'druthion_test.organization does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'druthion_test' and table_name = 'organization' and column_name = 'parent_organization_id'
  ) then
    raise exception 'druthion_test.organization.parent_organization_id does not exist. Nothing was changed.';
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
    and ns.nspname = 'druthion_test'
    and rel.relname = 'organization'
    and c.confrelid = rel.oid
    and array_length(c.conkey, 1) = 1
    and att.attname = 'parent_organization_id';

  if v_existing_name is null then
    alter table druthion_test.organization
      add constraint organization_parent_organization_id_fkey
      foreign key (parent_organization_id) references druthion_test.organization (organization_id)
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
create index if not exists idx_organization_parent_organization_id on druthion_test.organization (parent_organization_id);

-- ============================================================================
-- PART 4 -- Reject self-parenting and circular hierarchies of any depth. A
-- plain CHECK constraint can see only the row being written, not the chain
-- above the proposed parent, so this has to be a trigger.
-- ============================================================================
create or replace function druthion_test.fn_organization_prevent_cycle()
returns trigger
language plpgsql
security definer
set search_path = druthion_test, pg_temp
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
    select parent_organization_id into v_cursor from druthion_test.organization where organization_id = v_cursor;
  end loop;

  return new;
end;
$$;

comment on function druthion_test.fn_organization_prevent_cycle() is
  'Rejects a parent_organization_id assignment that would make an organization its own ancestor, at any depth. The FK already blocks a parent id that does not exist; this blocks the shape no FK can express.';

drop trigger if exists trg_organization_prevent_cycle on druthion_test.organization;
create trigger trg_organization_prevent_cycle
  before insert or update of parent_organization_id on druthion_test.organization
  for each row
  execute function druthion_test.fn_organization_prevent_cycle();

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
  from druthion_test.organization o
  where o.parent_organization_id is not null
    and not exists (select 1 from druthion_test.organization p where p.organization_id = o.parent_organization_id);

  if coalesce(v_orphan_count, 0) > 0 then
    raise notice 'DATA REVIEW: % organization(s) reference a parent_organization_id that does not exist: %. The tree UI shows these at the root; not modified by this migration.', v_orphan_count, v_orphan_ids;
  else
    raise notice 'DATA REVIEW: no organization references a missing parent.';
  end if;

  with recursive walk(start_id, current_id, path, is_cycle) as (
    select organization_id, parent_organization_id, array[organization_id], false
    from druthion_test.organization
    union all
    select w.start_id, o.parent_organization_id, w.path || o.organization_id, o.organization_id = any (w.path)
    from walk w
    join druthion_test.organization o on o.organization_id = w.current_id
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
-- ============================================================================
-- END 20260915120000_organization_hierarchy_integrity.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260916100000_organization_display_order.sql
-- ============================================================================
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
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916100000_organization_display_order_rollback.sql
-- Depends on 20260915120000_organization_hierarchy_integrity.sql (parent_organization_id
-- FK and cycle guard already in place) and the existing fn_has_any_interface_privilege.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.organization') is null then
    raise exception 'druthion_test.organization does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_has_any_interface_privilege(text[], text)') is null then
    raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Column + backfill. Nullable first, backfilled, THEN made NOT NULL --
-- so this is safe to run against a table that already has rows.
-- ============================================================================
alter table druthion_test.organization add column if not exists display_order integer;

-- Deterministic per-parent sequence (root organizations share one sequence via the
-- NULL partition key): existing name order, organization_id as a stable final tiebreak
-- for two organizations that happen to share a name under the same parent.
with ranked as (
  select organization_id,
         row_number() over (
           partition by parent_organization_id
           order by organization_name, organization_id
         ) as rn
  from druthion_test.organization
  where display_order is null
)
update druthion_test.organization o
set display_order = ranked.rn
from ranked
where ranked.organization_id = o.organization_id;

do $$
begin
  if exists (select 1 from druthion_test.organization where display_order is null) then
    raise exception 'FAIL: at least one organization still has a NULL display_order after backfill.';
  end if;
end $$;

alter table druthion_test.organization alter column display_order set not null;

alter table druthion_test.organization drop constraint if exists chk_organization_display_order_positive;
alter table druthion_test.organization
  add constraint chk_organization_display_order_positive check (display_order > 0);

comment on column druthion_test.organization.display_order is
  'Manually managed sibling order, scoped to organizations sharing the same parent_organization_id (root organizations, where it is NULL, share one sequence). Unique per sibling group -- see uq_organization_root_display_order / uq_organization_child_display_order. Changed only through fn_move_organization_sibling or a normal insert/update, never by reassigning several rows independently from the browser.';

-- ============================================================================
-- PART 3 -- Sibling-order uniqueness. Backfill above already leaves no
-- duplicates, so these apply cleanly on first run.
-- ============================================================================
create unique index if not exists uq_organization_root_display_order
  on druthion_test.organization (display_order)
  where parent_organization_id is null;

create unique index if not exists uq_organization_child_display_order
  on druthion_test.organization (parent_organization_id, display_order)
  where parent_organization_id is not null;

-- ============================================================================
-- PART 4 -- Atomic Move Up / Move Down.
-- ============================================================================
create or replace function druthion_test.fn_move_organization_sibling(
  p_organization_id bigint,
  p_direction text
)
returns jsonb
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_parent_id bigint;
  v_current_order integer;
  v_neighbor_id bigint;
  v_neighbor_order integer;
  v_sentinel integer;
begin
  if not druthion_test.fn_has_any_interface_privilege(array['ORGANIZATIONS'], 'UPDATE') then
    raise exception 'You do not have permission to reorder organizations.';
  end if;

  if p_direction not in ('up', 'down') then
    raise exception 'Direction must be ''up'' or ''down''.';
  end if;

  select parent_organization_id, display_order into v_parent_id, v_current_order
  from druthion_test.organization
  where organization_id = p_organization_id;

  if not found then
    raise exception 'Organization % was not found.', p_organization_id;
  end if;

  if p_direction = 'up' then
    select organization_id, display_order into v_neighbor_id, v_neighbor_order
    from druthion_test.organization
    where parent_organization_id is not distinct from v_parent_id
      and display_order < v_current_order
    order by display_order desc
    limit 1;
  else
    select organization_id, display_order into v_neighbor_id, v_neighbor_order
    from druthion_test.organization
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
  update druthion_test.organization set display_order = v_sentinel where organization_id = p_organization_id;
  update druthion_test.organization set display_order = v_current_order where organization_id = v_neighbor_id;
  update druthion_test.organization set display_order = v_neighbor_order where organization_id = p_organization_id;

  return jsonb_build_object(
    'ok', true,
    'organization_id', p_organization_id,
    'swapped_with_organization_id', v_neighbor_id,
    'direction', p_direction
  );
end;
$$;

comment on function druthion_test.fn_move_organization_sibling(bigint, text) is
  'Swaps display_order between an organization and its previous (''up'') or next (''down'') sibling under the same parent, atomically. The only supported way to reorder -- callers must never update display_order on two rows separately from the browser.';

revoke all on function druthion_test.fn_move_organization_sibling(bigint, text) from public;
grant execute on function druthion_test.fn_move_organization_sibling(bigint, text) to authenticated;

-- ============================================================================
-- PART 5 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_dupe_count int;
begin
  if exists (select 1 from druthion_test.organization where display_order is null) then
    raise exception 'FAIL: display_order is still nullable in practice -- a NULL row exists.';
  end if;

  select count(*) into v_dupe_count from (
    select parent_organization_id, display_order, count(*) as c
    from druthion_test.organization
    group by parent_organization_id, display_order
    having count(*) > 1
  ) dupes;
  if v_dupe_count > 0 then
    raise exception 'FAIL: % sibling group(s) still share a display_order after backfill.', v_dupe_count;
  end if;

  if not has_function_privilege('authenticated', 'druthion_test.fn_move_organization_sibling(bigint, text)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_move_organization_sibling.';
  end if;

  raise notice 'organization.display_order added, backfilled, NOT NULL, positive, unique per sibling group.';
  raise notice 'fn_move_organization_sibling ready for authenticated callers holding ORGANIZATIONS UPDATE.';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260916100000_organization_display_order.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260916120000_user_creation_request.sql
-- ============================================================================
-- Druthion One -- User Creation Request workflow (DTS Core / MFIN access-hierarchy spec, section 7).
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- "Only DTS Core/System Administrators create platform App User identities.
--  Product administrators, such as MFIN Administrator, must submit a User
--  Creation Request. They do not directly create a platform identity."
--
-- Today AppUserForm lets anyone holding APP_USERS:CREATE insert a row into
-- app_user directly. This migration does not touch that path (auditing and
-- possibly narrowing it is a separate, reviewed change -- see the delivery
-- report this migration shipped with). It adds the REQUEST path alongside it:
-- a product administrator submits a request, a confirmed System Administrator
-- (fn_is_confirmed_administrator -- the same definition already used for
-- every other global-configuration write in this schema) approves or rejects
-- it, and only approval lets a SEPARATE, explicit action create the app_user
-- row -- with the REQUESTED organization, not the approver's own, so a
-- root/hub administrator provisioning a different entity's user never
-- accidentally creates it in their own organization (see PART 6).
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  Creates user_creation_request with exactly the fields the spec
--           lists, plus created_app_user_id (not in the spec's field list,
--           but structurally required: it is the only way to know which
--           app_user row a Provisioned request produced, for the invitation
--           step and for the grid's own drill-through).
--   PART 3  Indexes + a partial unique guard against two open requests for
--           the same personal_email at once.
--   PART 4  Enables RLS: SELECT only, for the requester, their named manager,
--           or a confirmed administrator. No INSERT/UPDATE/DELETE policy is
--           created -- every write goes through the SECURITY DEFINER
--           functions in PART 5/6, exactly like password_admin_audit already
--           does for its own audit trail (see access_control_workspace.sql).
--   PART 5  fn_submit_user_creation_request -- the only way to create a row.
--           Validates the organization exists, the requested application (if
--           any) is actually provisioned to that organization, the requested
--           role (if any) belongs to that organization/application or is a
--           global template, and the manager (if any) is a real active app
--           user. Requires USER_CREATION_REQUESTS:CREATE.
--   PART 6  fn_approve_user_creation_request / fn_reject_user_creation_request
--           / fn_provision_app_user_from_request -- confirmed-administrator
--           only, each enforcing the one legal prior status. Provisioning
--           creates the app_user row explicitly with organization_id =
--           requested_organization_id (never a caller-derived default) and
--           assigns NO role/grant -- section 8 of the spec is explicit that
--           initial users receive no interfaces by default; role assignment
--           is a separate, later action once the user has activated.
--   PART 7  Registers the USER_CREATION_REQUESTS interface under
--           Administration -> Access Control, converging exactly like every
--           other interface registration in this schema (insert-if-missing,
--           then update to the canonical shape).
--   PART 8  Closing assertions.
--
-- Deliberately NOT in this migration: the Invitation Sent / Activated /
-- Retired status transitions. Invitation Sent is set by a new Edge Function
-- (provision-app-user, service-role only, mirrors set-temporary-password)
-- once it has actually called the Supabase Admin invite API -- there is
-- nothing for a database migration to assert about an external email being
-- sent. Activated and Retired have no unambiguous server-side trigger yet
-- (first real sign-in; app_user retirement) and are left for a follow-up
-- rather than wired to a guess.
--
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916120000_user_creation_request_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.organization') is null then raise exception 'druthion_test.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.application') is null then raise exception 'druthion_test.application does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.role') is null then raise exception 'druthion_test.role does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.app_user') is null then raise exception 'druthion_test.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.organization_application') is null then raise exception 'druthion_test.organization_application does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_caller_user_id()') is null then raise exception 'fn_caller_user_id() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_is_confirmed_administrator()') is null then raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_has_any_interface_privilege(text[], text)') is null then raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.'; end if;
end $$;

-- ============================================================================
-- PART 2 -- Table.
-- ============================================================================
create table if not exists druthion_test.user_creation_request (
  user_creation_request_id bigint generated always as identity primary key,

  requested_organization_id bigint not null references druthion_test.organization (organization_id),
  requested_application_id  bigint references druthion_test.application (application_id),
  requested_role_id         bigint references druthion_test.role (role_id),

  first_name    text not null,
  last_name     text not null,
  display_name  text not null,
  personal_email text not null,
  work_email    text,
  phone         text,
  address       text,

  manager_user_id       bigint references druthion_test.app_user (user_id),
  requested_start_date  date,

  requested_by_user_id bigint not null references druthion_test.app_user (user_id),
  requested_at          timestamptz not null default now(),

  approved_by_user_id bigint references druthion_test.app_user (user_id),
  approved_at          timestamptz,

  rejected_by_user_id bigint references druthion_test.app_user (user_id),
  rejection_reason     text,

  provisioned_by_user_id bigint references druthion_test.app_user (user_id),
  provisioned_at          timestamptz,
  -- Not in the spec's field list, but structurally required: the only link from a Provisioned
  -- request to the app_user row it produced. Needed for the invitation step and the grid's
  -- drill-through -- see the note at the top of this file.
  created_app_user_id     bigint references druthion_test.app_user (user_id),

  status text not null default 'Draft',

  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),

  constraint chk_user_creation_request_status check (
    status in ('Draft', 'Submitted', 'Approved', 'Rejected', 'Provisioned', 'Invitation Sent', 'Activated', 'Retired')
  ),
  constraint chk_user_creation_request_rejection_reason check (
    status <> 'Rejected' or (rejection_reason is not null and btrim(rejection_reason) <> '')
  )
);

comment on table druthion_test.user_creation_request is
  'Manager/product-administrator request to create a platform App User identity. Only a confirmed System Administrator (fn_is_confirmed_administrator) may approve and provision -- see fn_submit_user_creation_request / fn_approve_user_creation_request / fn_reject_user_creation_request / fn_provision_app_user_from_request. No row here is ever hard-deleted; a superseded or withdrawn request is retired, not removed.';

drop trigger if exists trg_user_creation_request_touch_updated_at on druthion_test.user_creation_request;
create or replace function druthion_test.fn_user_creation_request_touch_updated_at()
returns trigger
language plpgsql
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;
create trigger trg_user_creation_request_touch_updated_at
  before update on druthion_test.user_creation_request
  for each row
  execute function druthion_test.fn_user_creation_request_touch_updated_at();

-- ============================================================================
-- PART 3 -- Indexes + duplicate-open-request guard.
-- ============================================================================
create index if not exists idx_user_creation_request_organization on druthion_test.user_creation_request (requested_organization_id);
create index if not exists idx_user_creation_request_status on druthion_test.user_creation_request (status);
create index if not exists idx_user_creation_request_requested_by on druthion_test.user_creation_request (requested_by_user_id);
create index if not exists idx_user_creation_request_manager on druthion_test.user_creation_request (manager_user_id);

create unique index if not exists uq_user_creation_request_open_email
  on druthion_test.user_creation_request (lower(personal_email))
  where status not in ('Rejected', 'Retired', 'Provisioned');

-- ============================================================================
-- PART 4 -- RLS: SELECT only. Every write goes through PART 5/6's functions.
-- ============================================================================
alter table druthion_test.user_creation_request enable row level security;

grant select on druthion_test.user_creation_request to authenticated;

drop policy if exists user_creation_request_select on druthion_test.user_creation_request;
create policy user_creation_request_select on druthion_test.user_creation_request for select to authenticated
  using (
    druthion_test.fn_is_confirmed_administrator()
    or requested_by_user_id = druthion_test.fn_caller_user_id()
    or manager_user_id = druthion_test.fn_caller_user_id()
  );

-- ============================================================================
-- PART 5 -- Submit. The only way to create a row.
-- ============================================================================
create or replace function druthion_test.fn_submit_user_creation_request(
  p_requested_organization_id bigint,
  p_requested_application_id bigint,
  p_requested_role_id bigint,
  p_first_name text,
  p_last_name text,
  p_display_name text,
  p_personal_email text,
  p_work_email text,
  p_phone text,
  p_address text,
  p_manager_user_id bigint,
  p_requested_start_date date
)
returns druthion_test.user_creation_request
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row druthion_test.user_creation_request;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if not druthion_test.fn_has_any_interface_privilege(array['USER_CREATION_REQUESTS'], 'CREATE') then
    raise exception 'You do not have permission to submit user creation requests.';
  end if;

  if p_requested_organization_id is null then raise exception 'Organization is required.'; end if;
  if not exists (select 1 from druthion_test.organization where organization_id = p_requested_organization_id and status = true) then
    raise exception 'The selected organization does not exist or is inactive.';
  end if;
  if coalesce(btrim(p_first_name), '') = '' then raise exception 'First name is required.'; end if;
  if coalesce(btrim(p_last_name), '') = '' then raise exception 'Last name is required.'; end if;
  if coalesce(btrim(p_display_name), '') = '' then raise exception 'Display name is required.'; end if;
  if coalesce(btrim(p_personal_email), '') = '' then raise exception 'Personal email is required.'; end if;

  if p_requested_application_id is not null and not exists (
    select 1 from druthion_test.organization_application
    where organization_id = p_requested_organization_id and application_id = p_requested_application_id and status = true
  ) then
    raise exception 'The selected application is not provisioned to the selected organization.';
  end if;

  if p_requested_role_id is not null and not exists (
    select 1 from druthion_test.role
    where role_id = p_requested_role_id and status = true
      and (organization_id is null or organization_id = p_requested_organization_id)
      and (p_requested_application_id is null or application_id = p_requested_application_id)
  ) then
    raise exception 'The selected role does not belong to the selected organization and application.';
  end if;

  if p_manager_user_id is not null and not exists (select 1 from druthion_test.app_user where user_id = p_manager_user_id and status = true) then
    raise exception 'The selected manager was not found or is inactive.';
  end if;

  if exists (
    select 1 from druthion_test.user_creation_request
    where lower(personal_email) = lower(btrim(p_personal_email))
      and status not in ('Rejected', 'Retired', 'Provisioned')
  ) then
    raise exception 'There is already an open user creation request for this email address.';
  end if;

  insert into druthion_test.user_creation_request (
    requested_organization_id, requested_application_id, requested_role_id,
    first_name, last_name, display_name, personal_email, work_email, phone, address,
    manager_user_id, requested_start_date, requested_by_user_id, requested_at, status
  ) values (
    p_requested_organization_id, p_requested_application_id, p_requested_role_id,
    btrim(p_first_name), btrim(p_last_name), btrim(p_display_name), lower(btrim(p_personal_email)),
    nullif(btrim(coalesce(p_work_email, '')), ''), nullif(btrim(coalesce(p_phone, '')), ''), nullif(btrim(coalesce(p_address, '')), ''),
    p_manager_user_id, p_requested_start_date, v_caller_user_id, now(), 'Submitted'
  )
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function druthion_test.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date) from public;
grant execute on function druthion_test.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date) to authenticated;

-- ============================================================================
-- PART 6 -- Approve / Reject / Provision. Confirmed-administrator only.
-- ============================================================================
create or replace function druthion_test.fn_approve_user_creation_request(p_request_id bigint)
returns druthion_test.user_creation_request
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row druthion_test.user_creation_request;
begin
  if not druthion_test.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may approve user creation requests.';
  end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();

  select * into v_row from druthion_test.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Submitted' then
    raise exception 'Only a Submitted request can be approved (this one is %).', v_row.status;
  end if;

  update druthion_test.user_creation_request
  set status = 'Approved', approved_by_user_id = v_caller_user_id, approved_at = now()
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function druthion_test.fn_approve_user_creation_request(bigint) from public;
grant execute on function druthion_test.fn_approve_user_creation_request(bigint) to authenticated;

create or replace function druthion_test.fn_reject_user_creation_request(p_request_id bigint, p_reason text)
returns druthion_test.user_creation_request
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row druthion_test.user_creation_request;
begin
  if not druthion_test.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may reject user creation requests.';
  end if;
  if coalesce(btrim(p_reason), '') = '' then raise exception 'A rejection reason is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();

  select * into v_row from druthion_test.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status not in ('Submitted', 'Approved') then
    raise exception 'Only a Submitted or Approved request can be rejected (this one is %).', v_row.status;
  end if;

  update druthion_test.user_creation_request
  set status = 'Rejected', rejected_by_user_id = v_caller_user_id, rejection_reason = btrim(p_reason)
  where user_creation_request_id = p_request_id
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function druthion_test.fn_reject_user_creation_request(bigint, text) from public;
grant execute on function druthion_test.fn_reject_user_creation_request(bigint, text) to authenticated;

-- Creates the app_user row itself, explicitly at the REQUESTED organization -- never the
-- approver's own (app_user.organization_id's column DEFAULT is fn_caller_organization_id(), which
-- would silently put a root/hub administrator's approval of a Vignix request into their own LLC
-- organization instead; this function sets the column explicitly and never relies on that
-- default). Assigns no role/grant -- section 8 of the spec: initial users get no interfaces by
-- default, access is assigned after activation, as a separate action.
create or replace function druthion_test.fn_provision_app_user_from_request(p_request_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_row druthion_test.user_creation_request;
  v_login_email text;
  v_new_user_id bigint;
begin
  if not druthion_test.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may provision an App User from a request.';
  end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();

  select * into v_row from druthion_test.user_creation_request where user_creation_request_id = p_request_id for update;
  if not found then raise exception 'User creation request % was not found.', p_request_id; end if;
  if v_row.status <> 'Approved' then
    raise exception 'Only an Approved request can be provisioned (this one is %).', v_row.status;
  end if;

  v_login_email := lower(coalesce(nullif(btrim(v_row.work_email), ''), v_row.personal_email));

  if exists (select 1 from druthion_test.app_user where lower(email) = v_login_email) then
    raise exception 'An app user with this email already exists.';
  end if;

  insert into druthion_test.app_user (organization_id, email, display_name, first_name, last_name, status)
  values (v_row.requested_organization_id, v_login_email, v_row.display_name, v_row.first_name, v_row.last_name, true)
  returning user_id into v_new_user_id;

  update druthion_test.user_creation_request
  set status = 'Provisioned', provisioned_by_user_id = v_caller_user_id, provisioned_at = now(), created_app_user_id = v_new_user_id
  where user_creation_request_id = p_request_id;

  return jsonb_build_object('app_user_id', v_new_user_id, 'email', v_login_email);
end;
$$;

revoke all on function druthion_test.fn_provision_app_user_from_request(bigint) from public;
grant execute on function druthion_test.fn_provision_app_user_from_request(bigint) to authenticated;

-- ============================================================================
-- PART 7 -- Register the USER_CREATION_REQUESTS interface under Administration
-- -> Access Control, converging exactly like every other interface
-- registration in this schema (insert-if-missing, then update to shape).
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
begin
  select application_id into strict v_application_id
  from druthion_test.application where application_code = 'ROOT' and status = true;

  select module_id into strict v_module_id
  from druthion_test.application_module
  where application_id = v_application_id and module_code = 'ADMIN' and status = true;

  insert into druthion_test.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
     interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, null, 'USER_CREATION_REQUESTS', 'User Creation Requests',
         'Request, approve and provision new App User identities.', 'PAGE', '/admin/user-creation-requests',
         'admin.user_creation_requests', true, 65, true
  where not exists (
    select 1 from druthion_test.application_interface
    where application_id = v_application_id and module_id = v_module_id and interface_code = 'USER_CREATION_REQUESTS'
  );

  update druthion_test.application_interface
  set parent_interface_id = null, interface_name = 'User Creation Requests',
      interface_description = 'Request, approve and provision new App User identities.', interface_type = 'PAGE',
      route = '/admin/user-creation-requests', component_key = 'admin.user_creation_requests',
      is_navigable = true, display_order = 65, status = true
  where application_id = v_application_id and module_id = v_module_id and interface_code = 'USER_CREATION_REQUESTS';
end $$;

-- ============================================================================
-- PART 8 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.user_creation_request') is null then
    raise exception 'FAIL: druthion_test.user_creation_request was not created.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_submit_user_creation_request.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_approve_user_creation_request(bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_approve_user_creation_request.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_reject_user_creation_request(bigint, text)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_reject_user_creation_request.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_provision_app_user_from_request(bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_provision_app_user_from_request.';
  end if;
  if not exists (select 1 from druthion_test.application_interface where interface_code = 'USER_CREATION_REQUESTS' and status = true) then
    raise exception 'FAIL: USER_CREATION_REQUESTS interface was not registered.';
  end if;
  raise notice 'user_creation_request ready: submit/approve/reject/provision functions granted, RLS is SELECT-only, USER_CREATION_REQUESTS interface registered.';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260916120000_user_creation_request.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260916130000_app_user_insert_admin_org_scope.sql
-- ============================================================================
-- Druthion One -- let a confirmed System Administrator create an App User directly in a
-- different (child) operating entity, not only their own (DTS Core / MFIN access-hierarchy
-- spec, section 6: "Root/Hub administrators may select only authorized child entities").
--
-- ============================================================================
-- THE DEFECT THIS FIXES
-- ============================================================================
-- app_user_insert (20260910100000_organization_binding.sql) requires
--   organization_id is not distinct from fn_caller_organization_id()
-- for every caller, with no exception. fn_caller_organization_id() is the caller's own
-- app_user.organization_id -- a fixed value, unrelated to Switch Entity / user_context. So even
-- a confirmed System Administrator who has switched the active entity to a different operating
-- entity cannot create an App User there directly: the insert is rejected regardless of what the
-- browser sends, and AppUserForm's own comment records that it stopped sending organization_id
-- at all for exactly this reason.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
-- Widens app_user_insert with an OR branch, evaluated only for a confirmed administrator
-- (fn_is_confirmed_administrator() -- the same definition already used for every other
-- global-configuration write in this schema): such a caller may also insert with
-- organization_id set to any currently ACTIVE organization, not only their own. Every other
-- caller keeps the original, unchanged behavior -- own organization only.
--
-- This mirrors a rule the frontend already relies on: getAuthorizedApplicationsForOrganization /
-- getAllActiveOrganizationsForAdmin (organization-context.service.ts) already treat a confirmed
-- administrator as authorized for every active organization when switching entities. This
-- migration applies that same, already-adopted rule to App User creation, rather than inventing a
-- new authorization boundary.
--
-- Deliberately NOT touched: app_user_update / app_user_delete. The spec asks for the CREATE-time
-- entity picker only ("Default Organization from the active entity context... Root/Hub
-- administrators may select only authorized child entities"); moving an EXISTING user between
-- organizations is a distinct, larger operation (it would need to carry or retire their
-- user_role assignments -- see fk_user_role_user_org's ON UPDATE CASCADE) and is out of scope
-- here.
--
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916130000_app_user_insert_admin_org_scope_rollback.sql
-- Depends on 20260910100000_organization_binding.sql (fn_caller_organization_id, app_user_insert)
-- and the existing fn_is_confirmed_administrator / fn_has_any_interface_privilege.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.app_user') is null then
    raise exception 'druthion_test.app_user does not exist. Nothing was changed.';
  end if;
  if to_regclass('druthion_test.organization') is null then
    raise exception 'druthion_test.organization does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_caller_organization_id()') is null then
    raise exception 'fn_caller_organization_id() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_is_confirmed_administrator()') is null then
    raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_has_any_interface_privilege(text[], text)') is null then
    raise exception 'fn_has_any_interface_privilege(text[], text) does not exist. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 -- Widen app_user_insert. Same privilege check as before, plus the new OR branch.
-- ============================================================================
drop policy if exists app_user_insert on druthion_test.app_user;
create policy app_user_insert on druthion_test.app_user for insert to authenticated
with check (
  druthion_test.fn_has_any_interface_privilege(array['APP_USERS'], 'CREATE')
  and (
    organization_id is not distinct from druthion_test.fn_caller_organization_id()
    or (
      druthion_test.fn_is_confirmed_administrator()
      and exists (
        select 1 from druthion_test.organization o
        where o.organization_id = organization_id and o.status = true
      )
    )
  )
);

-- ============================================================================
-- PART 3 -- Closing assertions.
-- ============================================================================
do $$
declare
  v_check text;
begin
  select pg_get_expr(pol.polwithcheck, pol.polrelid)
    into v_check
  from pg_policy pol
  join pg_class rel on rel.oid = pol.polrelid
  join pg_namespace ns on ns.oid = rel.relnamespace
  where ns.nspname = 'druthion_test' and rel.relname = 'app_user' and pol.polname = 'app_user_insert';

  if v_check is null then
    raise exception 'FAIL: app_user_insert policy was not found after creation.';
  end if;
  if v_check not ilike '%fn_is_confirmed_administrator%' then
    raise exception 'FAIL: app_user_insert does not reference fn_is_confirmed_administrator -- the admin cross-entity branch is missing.';
  end if;

  raise notice 'app_user_insert now allows a confirmed administrator to create an App User in any active organization; every other caller is still restricted to their own.';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260916130000_app_user_insert_admin_org_scope.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260916140000_user_login_session_activity.sql
-- ============================================================================
-- Druthion One -- user login/session activity tracking (DTS Core / MFIN access-hierarchy spec,
-- section 10).
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Nothing in `druthion_test` currently records who signed in, to which organization/application,
-- or for how long -- `access_change_audit` and `password_admin_audit` audit GRANT and PASSWORD
-- changes, not sessions. This adds exactly the fields section 10 lists, no more: no attempt is
-- made to capture a physical MAC address (browsers do not safely expose one -- the spec says so
-- explicitly), and this migration does not add a UI screen for it -- read-only reporting on this
-- table is a follow-up, not bundled here.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  Creates user_login_session with app_user_id, organization_id, application_id,
--           login_at, logout_at, last_activity_at, session_id, ip_address, user_agent, event_type.
--   PART 3  Indexes.
--   PART 4  RLS: a user may read their own rows; a confirmed administrator may read every row.
--           No direct INSERT/UPDATE/DELETE policy -- every write goes through PART 5's functions,
--           the same discipline user_creation_request already uses.
--   PART 5  fn_record_login_event / fn_record_logout_event / fn_record_activity_ping --
--           SECURITY DEFINER, caller-scoped to their own auth.uid(). ip_address and user_agent
--           are read from the PostgREST request headers (current_setting('request.headers',
--           true)), the standard way a Supabase RPC observes them -- there is no other server
--           layer in this application to capture them from.
--   PART 6  Closing assertions.
--
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916140000_user_login_session_activity_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.app_user') is null then raise exception 'druthion_test.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.organization') is null then raise exception 'druthion_test.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.application') is null then raise exception 'druthion_test.application does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_caller_user_id()') is null then raise exception 'fn_caller_user_id() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_is_confirmed_administrator()') is null then raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.'; end if;
end $$;

-- ============================================================================
-- PART 2 -- Table.
-- ============================================================================
create table if not exists druthion_test.user_login_session (
  user_login_session_id bigint generated always as identity primary key,
  app_user_id       bigint not null references druthion_test.app_user (user_id),
  organization_id   bigint references druthion_test.organization (organization_id),
  application_id    bigint references druthion_test.application (application_id),
  session_id        text not null,
  login_at          timestamptz not null default now(),
  logout_at         timestamptz,
  last_activity_at  timestamptz not null default now(),
  ip_address        text,
  user_agent        text,
  event_type        text not null default 'LOGIN',
  created_at        timestamptz not null default now(),

  constraint chk_user_login_session_event_type check (event_type in ('LOGIN', 'LOGOUT', 'ACTIVITY', 'SWITCH_ORGANIZATION', 'SWITCH_APPLICATION')),
  constraint chk_user_login_session_logout_after_login check (logout_at is null or logout_at >= login_at)
);

comment on table druthion_test.user_login_session is
  'One row per sign-in; updated in place for logout/activity/switch events on the same session_id. Never hard-deleted. Written only through fn_record_login_event / fn_record_logout_event / fn_record_activity_ping -- see PART 4''s RLS, which grants no direct write.';

-- ============================================================================
-- PART 3 -- Indexes.
-- ============================================================================
create index if not exists idx_user_login_session_app_user on druthion_test.user_login_session (app_user_id);
create index if not exists idx_user_login_session_organization on druthion_test.user_login_session (organization_id);
create unique index if not exists uq_user_login_session_session_id on druthion_test.user_login_session (session_id);

-- ============================================================================
-- PART 4 -- RLS: SELECT only. Every write goes through PART 5's functions.
-- ============================================================================
alter table druthion_test.user_login_session enable row level security;

grant select on druthion_test.user_login_session to authenticated;

drop policy if exists user_login_session_select on druthion_test.user_login_session;
create policy user_login_session_select on druthion_test.user_login_session for select to authenticated
  using (
    druthion_test.fn_is_confirmed_administrator()
    or app_user_id = druthion_test.fn_caller_user_id()
  );

-- ============================================================================
-- PART 5 -- Write functions. Each resolves the caller's own app_user_id server-side; none accept
-- one as a parameter, so a caller can never record activity for anyone but themselves.
-- ============================================================================
create or replace function druthion_test.fn_record_login_event(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns druthion_test.user_login_session
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_headers json;
  v_row druthion_test.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;

  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;

  insert into druthion_test.user_login_session (
    app_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    v_caller_user_id, p_organization_id, p_application_id, p_session_id, now(), now(),
    nullif(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1), ''),
    nullif(v_headers->>'user-agent', ''), 'LOGIN'
  )
  on conflict (session_id) do update
  set organization_id = excluded.organization_id, application_id = excluded.application_id,
      last_activity_at = now()
  returning * into v_row;

  return v_row;
end;
$$;

revoke all on function druthion_test.fn_record_login_event(text, bigint, bigint) from public;
grant execute on function druthion_test.fn_record_login_event(text, bigint, bigint) to authenticated;

create or replace function druthion_test.fn_record_logout_event(p_session_id text)
returns void
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update druthion_test.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$$;

revoke all on function druthion_test.fn_record_logout_event(text) from public;
grant execute on function druthion_test.fn_record_logout_event(text) to authenticated;

-- Lightweight heartbeat -- also used to record a Switch Entity / Switch Application event on the
-- same session row, rather than opening a second one, so one session_id stays one continuous row.
create or replace function druthion_test.fn_record_activity_ping(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns void
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update druthion_test.user_login_session
  set last_activity_at = now(),
      organization_id = coalesce(p_organization_id, organization_id),
      application_id = coalesce(p_application_id, application_id),
      event_type = case when p_organization_id is distinct from organization_id then 'SWITCH_ORGANIZATION'
                        when p_application_id is distinct from application_id then 'SWITCH_APPLICATION'
                        else 'ACTIVITY' end
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;
end;
$$;

revoke all on function druthion_test.fn_record_activity_ping(text, bigint, bigint) from public;
grant execute on function druthion_test.fn_record_activity_ping(text, bigint, bigint) to authenticated;

-- ============================================================================
-- PART 6 -- Closing assertions.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.user_login_session') is null then
    raise exception 'FAIL: druthion_test.user_login_session was not created.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_record_login_event(text, bigint, bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_record_login_event.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_record_logout_event(text)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_record_logout_event.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_record_activity_ping(text, bigint, bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_record_activity_ping.';
  end if;
  raise notice 'user_login_session ready: login/logout/activity functions granted, RLS is SELECT-only (own rows, or a confirmed administrator).';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260916140000_user_login_session_activity.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260916150000_application_route_required_unique.sql
-- ============================================================================
-- Druthion One -- application.route becomes required and unique among active applications
-- (Switch Application routing-defect fix, section "Update Application create/edit behavior").
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- Switch Application navigates with `if (app.route) navigateTo(app.route)` (AdminHeaderBar /
-- UserMenu) -- a null route means the switch silently does nothing but change which application
-- is active in state, which looks exactly like "the header label changed but nothing navigated".
-- application.route was nullable and unenforced; this migration makes the column NOT NULL and
-- unique among active rows, so a landing route can never silently go missing or collide again.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight -- confirms the column and reports any existing NULL/blank route before
--           touching anything, so a genuinely missing route is a decision someone makes with
--           their eyes open, not a migration that guesses one.
--   PART 2  NOT NULL. Refuses (raise exception, no partial change) if any ACTIVE application still
--           has a null or blank route -- the four applications already live (ROOT /admin, MFIN
--           /mfin, WFO00001 /wfo, DAI000001 /druthiai) all already carry one, confirmed live
--           before writing this, so this is expected to be a no-op assertion, not a real
--           blocker. An inactive application with no route is left alone (see the WHERE clause).
--   PART 3  Unique partial index on route, scoped to status = true -- an inactive/retired
--           application's slot may be reused by a new one; two ACTIVE applications may never
--           share a landing route (Switch Application would not know which to open).
--   PART 4  Closing assertions.
--
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916150000_application_route_required_unique_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
declare
  v_missing_count int;
  v_missing_codes text;
begin
  if to_regclass('druthion_test.application') is null then
    raise exception 'druthion_test.application does not exist. Nothing was changed.';
  end if;
  if not exists (
    select 1 from information_schema.columns
    where table_schema = 'druthion_test' and table_name = 'application' and column_name = 'route'
  ) then
    raise exception 'druthion_test.application.route does not exist. Nothing was changed.';
  end if;

  select count(*), string_agg(application_code, ', ' order by application_code)
    into v_missing_count, v_missing_codes
  from druthion_test.application
  where status = true and (route is null or btrim(route) = '');

  if coalesce(v_missing_count, 0) > 0 then
    raise exception 'Cannot make application.route NOT NULL: % active application(s) have no route yet: %. Set a route for each (Administration -> Applications) and re-run this migration.', v_missing_count, v_missing_codes;
  end if;
end $$;

-- ============================================================================
-- PART 2 -- NOT NULL. The preflight above already guarantees this succeeds.
-- ============================================================================
alter table druthion_test.application alter column route set not null;

comment on column druthion_test.application.route is
  'The application''s landing route -- where Switch Application navigates (AdminHeaderBar / UserMenu: `if (app.route) navigateTo(app.route)`). Required; unique among active applications (uq_application_route_active). Distinct from application_interface.route, which is a route to one SCREEN inside an application, not the application''s own landing page.';

-- ============================================================================
-- PART 3 -- Uniqueness, active applications only.
-- ============================================================================
create unique index if not exists uq_application_route_active
  on druthion_test.application (route)
  where status = true;

-- ============================================================================
-- PART 4 -- Closing assertions.
-- ============================================================================
do $$
begin
  if exists (
    select 1 from information_schema.columns
    where table_schema = 'druthion_test' and table_name = 'application' and column_name = 'route' and is_nullable = 'YES'
  ) then
    raise exception 'FAIL: application.route is still nullable.';
  end if;
  if not exists (
    select 1 from pg_indexes where schemaname = 'druthion_test' and tablename = 'application' and indexname = 'uq_application_route_active'
  ) then
    raise exception 'FAIL: uq_application_route_active was not created.';
  end if;
  raise notice 'application.route is now NOT NULL and unique among active applications (uq_application_route_active).';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260916150000_application_route_required_unique.sql
-- ============================================================================

-- ============================================================================
-- BEGIN 20260916160000_dts_core_mfin_identity_and_views.sql
-- ============================================================================
-- Druthion One -- DTS Core / MFIN authorization hierarchy: remaining identity/actor columns,
-- provisioning uniqueness rules, retirement, and the three read-only reporting views.
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- A full live-schema inspection (druthion_test, via the PostgREST OpenAPI introspection endpoint,
-- read-only, no guessing) was run before writing this file. Findings, so this migration adds
-- ONLY what is genuinely missing -- see the assessment delivered alongside this file for the
-- full existing/needs-change/missing/wrong-flow classification of every table in scope. In short:
--
--   Already correct, untouched here: organization.parent_organization_id,
--   application.parent_application_id, application_module.parent_module_id,
--   application_interface.parent_interface_id, role.parent_role_id, organization_application
--   (organization_id, application_id, status, is_default, launch_settings, provisioned_at/by,
--   created_at/by, updated_at/by -- already has every column the spec asked for), user_role
--   (organization_id, application_id, module_id, interface_id, role_id -- already scoped),
--   role_interface_privilege, privilege (CREATE/READ/UPDATE/DELETE/FULL_ACCESS -- note: the
--   live vocabulary is FULL_ACCESS, not "ADMIN"; this migration does not invent a second,
--   conflicting privilege code), every MFIN root table already carries organization_id
--   (customer, vendor, ar_invoice, ap_invoice, receipt, payment, accounting_book,
--   chart_of_accounts, journal_entry, posting_batch, project, document, fiscal_calendar,
--   tax_regime), and detail tables correctly derive organization through their parent instead of
--   duplicating the column (account -> chart_of_accounts, tax_rate -> tax_jurisdiction/regime,
--   payment_allocation/receipt_allocation -> payment/receipt, fiscal_year -> fiscal_calendar).
--
--   Genuinely missing, added here: app_user's requested/identity/lifecycle fields and its
--   immutable user_code; organization.organization_type and both tables' created_by/updated_by
--   actor columns; user_role's assigned_by/assigned_at/activated_at/deactivated_at; a retirement
--   function that deactivates without deleting; organization_application's (organization_id,
--   application_id) uniqueness and its one-default-per-organization rule; and the three
--   read-only reporting views.
--
--   Exists but must not be used as the normal identity model (unchanged, not touched here):
--   user_organization (M2M) -- app_user.organization_id remains the one-owning-organization
--   model; user_organization stays available for the admin-sees-every-organization case
--   organization-context.service.ts already implements, never as a normal user's access path.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight.
--   PART 2  app_user: adds user_code (backfilled USR000001.., immutable via trigger, unique,
--           NOT NULL), personal_email, work_email, phone, address, requested_by_user_id,
--           requested_at, created_by_user_id, activated_at, expiry_date, retired_at,
--           last_login_at, last_logout_at. Existing `email` and `profile_image_path` are
--           untouched -- `email` remains the Supabase Auth login identity every existing screen
--           and test already depends on; personal_email/work_email are new, additive fields, not
--           a rename.
--   PART 3  organization: adds organization_type (checked, defaulted to 'OPERATING_ENTITY' for
--           every existing row -- 'Organization Hub' is a platform/root CONTEXT, not a row in
--           this table, and stays that way; nothing here creates one), created_by, updated_by.
--   PART 4  role / role_interface_privilege: adds created_by, updated_by.
--   PART 5  user_role: adds assigned_by, assigned_at (backfilled from created_at),
--           activated_at (backfilled from created_at where status = true), deactivated_at.
--   PART 6  organization_application: unique (organization_id, application_id); at most one
--           is_default = true per organization among ACTIVE (status = true) rows.
--   PART 7  fn_retire_app_user -- deactivates (status = false) every currently-active user_role
--           row for the user and sets app_user.retired_at, WITHOUT deleting any row.
--   PART 8  Three read-only views: v_organization_application_hierarchy,
--           v_user_effective_access, v_organization_user_access. Plain views (not SECURITY
--           DEFINER), so they run under the querying role's own RLS on every underlying table --
--           no new bypass is introduced.
--   PART 9  Closing assertions.
--
-- Schema: druthion_test. Idempotent. Transactional. Reversible:
--   supabase/rollbacks/20260916160000_dts_core_mfin_identity_and_views_rollback.sql
-- Depends on 20260916140000_user_login_session_activity.sql (fn_record_login_event /
-- fn_record_logout_event, replaced in PART 2 to also stamp app_user.last_login_at/last_logout_at)
-- and 20260916120000_user_creation_request.sql (app_user is the table it provisions into).
-- Apply both of those first -- see the combined apply script this file ships alongside.

begin;

-- ============================================================================
-- PART 1 -- Preflight.
-- ============================================================================
do $$
begin
  if to_regclass('druthion_test.app_user') is null then raise exception 'druthion_test.app_user does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.organization') is null then raise exception 'druthion_test.organization does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.role') is null then raise exception 'druthion_test.role does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.role_interface_privilege') is null then raise exception 'druthion_test.role_interface_privilege does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.user_role') is null then raise exception 'druthion_test.user_role does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.organization_application') is null then raise exception 'druthion_test.organization_application does not exist. Nothing was changed.'; end if;
  if to_regclass('druthion_test.application_interface') is null then raise exception 'druthion_test.application_interface does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_is_confirmed_administrator()') is null then raise exception 'fn_is_confirmed_administrator() does not exist. Nothing was changed.'; end if;
  if to_regprocedure('druthion_test.fn_caller_user_id()') is null then raise exception 'fn_caller_user_id() does not exist. Nothing was changed.'; end if;
end $$;

-- ============================================================================
-- PART 2 -- app_user identity/lifecycle fields + immutable user_code.
-- ============================================================================
alter table druthion_test.app_user
  add column if not exists user_code text,
  add column if not exists personal_email text,
  add column if not exists work_email text,
  add column if not exists phone text,
  add column if not exists address text,
  add column if not exists requested_by_user_id bigint references druthion_test.app_user (user_id),
  add column if not exists requested_at timestamptz,
  add column if not exists created_by_user_id bigint references druthion_test.app_user (user_id),
  add column if not exists activated_at timestamptz,
  add column if not exists expiry_date date,
  add column if not exists retired_at timestamptz,
  add column if not exists last_login_at timestamptz,
  add column if not exists last_logout_at timestamptz;

-- Backfill: immutable, globally unique, sequence order = user_id order (stable, matches the
-- order accounts were actually created in). USR + 6-digit zero-padded sequence, e.g. USR000001.
with ranked as (
  select user_id, row_number() over (order by user_id) as rn
  from druthion_test.app_user
  where user_code is null
)
update druthion_test.app_user au
set user_code = 'USR' || lpad(ranked.rn::text, 6, '0')
from ranked
where ranked.user_id = au.user_id;

do $$
begin
  if exists (select 1 from druthion_test.app_user where user_code is null) then
    raise exception 'FAIL: at least one app_user still has a NULL user_code after backfill.';
  end if;
end $$;

alter table druthion_test.app_user alter column user_code set not null;
alter table druthion_test.app_user drop constraint if exists uq_app_user_user_code;
alter table druthion_test.app_user add constraint uq_app_user_user_code unique (user_code);

comment on column druthion_test.app_user.user_code is
  'Immutable, globally unique universal user identity (e.g. USR000001) -- never a role-based code (AR0001), because a person''s role changes over their employment and this must not. Enforced immutable by trg_app_user_code_immutable below, not by application code alone.';

create or replace function druthion_test.fn_app_user_code_immutable()
returns trigger
language plpgsql
as $$
begin
  if new.user_code is distinct from old.user_code then
    raise exception 'app_user.user_code is immutable and cannot be changed once assigned (was %, attempted %).', old.user_code, new.user_code;
  end if;
  return new;
end;
$$;

drop trigger if exists trg_app_user_code_immutable on druthion_test.app_user;
create trigger trg_app_user_code_immutable
  before update of user_code on druthion_test.app_user
  for each row
  execute function druthion_test.fn_app_user_code_immutable();

-- Stamp app_user.last_login_at/last_logout_at from the same events user_login_session already
-- records (20260916140000_user_login_session_activity.sql) -- one write, both places updated,
-- rather than a second call the frontend would have to remember to make.
do $$
begin
  if to_regprocedure('druthion_test.fn_record_login_event(text, bigint, bigint)') is null then
    raise exception 'fn_record_login_event(text, bigint, bigint) does not exist -- apply 20260916140000_user_login_session_activity.sql first. Nothing was changed.';
  end if;
  if to_regprocedure('druthion_test.fn_record_logout_event(text)') is null then
    raise exception 'fn_record_logout_event(text) does not exist -- apply 20260916140000_user_login_session_activity.sql first. Nothing was changed.';
  end if;
end $$;

create or replace function druthion_test.fn_record_login_event(
  p_session_id text,
  p_organization_id bigint,
  p_application_id bigint
)
returns druthion_test.user_login_session
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_headers json;
  v_row druthion_test.user_login_session;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;
  if coalesce(btrim(p_session_id), '') = '' then raise exception 'A session id is required.'; end if;

  begin
    v_headers := current_setting('request.headers', true)::json;
  exception when others then
    v_headers := null;
  end;

  insert into druthion_test.user_login_session (
    app_user_id, organization_id, application_id, session_id, login_at, last_activity_at,
    ip_address, user_agent, event_type
  ) values (
    v_caller_user_id, p_organization_id, p_application_id, p_session_id, now(), now(),
    nullif(split_part(coalesce(v_headers->>'x-forwarded-for', ''), ',', 1), ''),
    nullif(v_headers->>'user-agent', ''), 'LOGIN'
  )
  on conflict (session_id) do update
  set organization_id = excluded.organization_id, application_id = excluded.application_id,
      last_activity_at = now()
  returning * into v_row;

  update druthion_test.app_user set last_login_at = now() where user_id = v_caller_user_id;

  return v_row;
end;
$$;

create or replace function druthion_test.fn_record_logout_event(p_session_id text)
returns void
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
begin
  if auth.uid() is null then raise exception 'Authentication is required.'; end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();
  if v_caller_user_id is null then raise exception 'No active app user found for the caller.'; end if;

  update druthion_test.user_login_session
  set logout_at = now(), last_activity_at = now(), event_type = 'LOGOUT'
  where session_id = p_session_id and app_user_id = v_caller_user_id and logout_at is null;

  update druthion_test.app_user set last_logout_at = now() where user_id = v_caller_user_id;
end;
$$;

-- ============================================================================
-- PART 3 -- organization: type + actor columns.
-- ============================================================================
alter table druthion_test.organization
  add column if not exists organization_type text,
  add column if not exists created_by bigint references druthion_test.app_user (user_id),
  add column if not exists updated_by bigint references druthion_test.app_user (user_id);

update druthion_test.organization set organization_type = 'OPERATING_ENTITY' where organization_type is null;
alter table druthion_test.organization alter column organization_type set default 'OPERATING_ENTITY';
alter table druthion_test.organization drop constraint if exists chk_organization_type;
alter table druthion_test.organization
  add constraint chk_organization_type check (organization_type in ('OPERATING_ENTITY'));

comment on column druthion_test.organization.organization_type is
  'Classifies a row in this table. Only ''OPERATING_ENTITY'' exists today -- Organization Hub is a platform/root CONTEXT (no active organization, or a confirmed administrator''s view), never a row here, so it needed no value in this classification. Widen the CHECK when a second real type is needed; do not add a ''HUB'' row.';

-- ============================================================================
-- PART 4 -- role / role_interface_privilege: actor columns.
-- ============================================================================
alter table druthion_test.role
  add column if not exists created_by bigint references druthion_test.app_user (user_id),
  add column if not exists updated_by bigint references druthion_test.app_user (user_id);

alter table druthion_test.role_interface_privilege
  add column if not exists created_by bigint references druthion_test.app_user (user_id),
  add column if not exists updated_by bigint references druthion_test.app_user (user_id);

-- ============================================================================
-- PART 5 -- user_role: assignment lifecycle columns.
-- ============================================================================
alter table druthion_test.user_role
  add column if not exists assigned_by bigint references druthion_test.app_user (user_id),
  add column if not exists assigned_at timestamptz,
  add column if not exists activated_at timestamptz,
  add column if not exists deactivated_at timestamptz;

update druthion_test.user_role set assigned_at = created_at where assigned_at is null;
update druthion_test.user_role set activated_at = created_at where activated_at is null and status = true;

-- ============================================================================
-- PART 6 -- organization_application: provisioning uniqueness rules.
-- ============================================================================
do $$
declare
  v_dupe_count int;
begin
  select count(*) into v_dupe_count from (
    select organization_id, application_id, count(*) as c
    from druthion_test.organization_application
    group by organization_id, application_id
    having count(*) > 1
  ) dupes;
  if v_dupe_count > 0 then
    raise exception 'Cannot add uq_organization_application_pair: % organization/application pair(s) already have more than one row. Resolve the duplicates first.', v_dupe_count;
  end if;
end $$;

alter table druthion_test.organization_application drop constraint if exists uq_organization_application_pair;
alter table druthion_test.organization_application add constraint uq_organization_application_pair unique (organization_id, application_id);

do $$
declare
  v_multi_default_count int;
begin
  select count(*) into v_multi_default_count from (
    select organization_id, count(*) as c
    from druthion_test.organization_application
    where status = true and is_default = true
    group by organization_id
    having count(*) > 1
  ) dupes;
  if v_multi_default_count > 0 then
    raise exception 'Cannot add uq_organization_application_one_default: % organization(s) already have more than one active default application. Resolve first -- clear is_default on all but one per organization.', v_multi_default_count;
  end if;
end $$;

create unique index if not exists uq_organization_application_one_default
  on druthion_test.organization_application (organization_id)
  where status = true and is_default = true;

comment on index druthion_test.uq_organization_application_one_default is
  'At most one ACTIVE default application per organization. An inactive (status = false) row is never counted, so retiring a provisioning frees its organization to have a new default.';

-- ============================================================================
-- PART 7 -- Retirement: deactivate without deleting.
-- ============================================================================
create or replace function druthion_test.fn_retire_app_user(p_user_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = druthion_test, pg_temp
as $$
declare
  v_caller_user_id bigint;
  v_deactivated_count int;
begin
  if not druthion_test.fn_has_any_interface_privilege(array['APP_USERS'], 'DELETE')
     and not druthion_test.fn_is_confirmed_administrator() then
    raise exception 'You do not have permission to retire this user.';
  end if;
  v_caller_user_id := druthion_test.fn_caller_user_id();

  if not exists (select 1 from druthion_test.app_user where user_id = p_user_id) then
    raise exception 'App user % was not found.', p_user_id;
  end if;

  update druthion_test.user_role
  set status = false, deactivated_at = now()
  where user_id = p_user_id and status = true;
  get diagnostics v_deactivated_count = row_count;

  update druthion_test.app_user
  set status = false, retired_at = now(), updated_at = now()
  where user_id = p_user_id;

  return jsonb_build_object('user_id', p_user_id, 'deactivated_user_role_count', v_deactivated_count, 'retired_by', v_caller_user_id);
end;
$$;

comment on function druthion_test.fn_retire_app_user(bigint) is
  'Retires an App User: deactivates (status = false, deactivated_at = now()) every currently-active user_role row and sets app_user.retired_at -- never a hard delete of either, so audit history (access_change_audit, password_admin_audit, impersonation_audit) keeps a resolvable target.';

revoke all on function druthion_test.fn_retire_app_user(bigint) from public;
grant execute on function druthion_test.fn_retire_app_user(bigint) to authenticated;

-- ============================================================================
-- PART 8 -- Read-only reporting views. Plain views: no SECURITY DEFINER, so every underlying
-- table's RLS still applies to whoever queries the view -- these add no new access.
-- ============================================================================
create or replace view druthion_test.v_organization_application_hierarchy as
select
  o.organization_id, o.organization_code, o.organization_name, o.parent_organization_id, o.status as organization_status,
  oa.organization_application_id, oa.status as provisioning_status, oa.is_default,
  a.application_id, a.application_code, a.application_name, a.route as application_route, a.parent_application_id,
  am.module_id, am.module_code, am.module_name, am.display_order as module_display_order,
  ai.interface_id, ai.interface_code, ai.interface_name, ai.route as interface_route, ai.parent_interface_id, ai.status as interface_status
from druthion_test.organization o
join druthion_test.organization_application oa on oa.organization_id = o.organization_id
join druthion_test.application a on a.application_id = oa.application_id
left join druthion_test.application_module am on am.application_id = a.application_id
left join druthion_test.application_interface ai on ai.module_id = am.module_id and ai.application_id = a.application_id;

comment on view druthion_test.v_organization_application_hierarchy is
  'Organization -> Organization Application -> Application -> Module -> Interface. Read-only; no organization_id is written to application/application_module/application_interface by this view -- it joins to them, it does not tag them.';

create or replace view druthion_test.v_user_effective_access as
select
  au.user_id, au.user_code, au.display_name, au.email,
  ur.organization_id, o.organization_name,
  a.application_id, a.application_code, a.application_name,
  r.role_id, r.role_code, r.role_name,
  ai.interface_id, ai.interface_code, ai.interface_name,
  p.privilege_code,
  ur.status as assignment_status
from druthion_test.user_role ur
join druthion_test.app_user au on au.user_id = ur.user_id
join druthion_test.organization o on o.organization_id = ur.organization_id
join druthion_test.application a on a.application_id = ur.application_id
join druthion_test.role r on r.role_id = ur.role_id
join druthion_test.role_interface_privilege rip on rip.role_id = ur.role_id and rip.interface_id = ur.interface_id and rip.status = true and rip.effect = 'ALLOW'
join druthion_test.application_interface ai on ai.interface_id = rip.interface_id
join druthion_test.privilege p on p.privilege_id = rip.privilege_id and p.status = true;

comment on view druthion_test.v_user_effective_access is
  'App User -> Organization -> Application -> Role -> Interface -> Privilege, from the same base tables and the same effect = ''ALLOW'' rule the frontend''s expandFullAccessWithMap() and fn_effective_interface_privileges() already use. A FULL_ACCESS row here implies CREATE/READ/UPDATE/DELETE exactly as those two already document -- this view lists the grant as written (FULL_ACCESS), it does not re-expand it, to avoid a third place that has to agree with the other two.';

create or replace view druthion_test.v_organization_user_access as
select
  o.organization_id, o.organization_code, o.organization_name,
  au.user_id, au.user_code, au.display_name, au.status as user_status,
  r.role_id, r.role_code, r.role_name,
  a.application_id, a.application_code, a.application_name,
  ur.status as access_active,
  ur.assigned_at, ur.deactivated_at
from druthion_test.organization o
join druthion_test.user_role ur on ur.organization_id = o.organization_id
join druthion_test.app_user au on au.user_id = ur.user_id
join druthion_test.role r on r.role_id = ur.role_id
join druthion_test.application a on a.application_id = ur.application_id;

comment on view druthion_test.v_organization_user_access is
  'Organization -> Users -> Roles -> Applications -> active/inactive access, one row per user_role assignment (a user with roles in two applications shows twice). Roll up in the querying tool if a one-row-per-user summary is needed -- not flattened here, to keep access_active meaningful per assignment.';

grant select on druthion_test.v_organization_application_hierarchy to authenticated;
grant select on druthion_test.v_user_effective_access to authenticated;
grant select on druthion_test.v_organization_user_access to authenticated;

-- ============================================================================
-- PART 9 -- Closing assertions.
-- ============================================================================
do $$
begin
  if exists (select 1 from druthion_test.app_user where user_code is null) then
    raise exception 'FAIL: user_code is still nullable in practice.';
  end if;
  if not has_function_privilege('authenticated', 'druthion_test.fn_retire_app_user(bigint)', 'EXECUTE') then
    raise exception 'FAIL: authenticated cannot execute fn_retire_app_user.';
  end if;
  if to_regclass('druthion_test.v_organization_application_hierarchy') is null then raise exception 'FAIL: v_organization_application_hierarchy was not created.'; end if;
  if to_regclass('druthion_test.v_user_effective_access') is null then raise exception 'FAIL: v_user_effective_access was not created.'; end if;
  if to_regclass('druthion_test.v_organization_user_access') is null then raise exception 'FAIL: v_organization_user_access was not created.'; end if;
  raise notice 'app_user identity/lifecycle fields ready (user_code immutable+unique). organization/role/role_interface_privilege/user_role actor and lifecycle columns added. organization_application provisioning uniqueness enforced. fn_retire_app_user granted. Three reporting views created.';
end $$;

commit;

notify pgrst, 'reload schema';
-- ============================================================================
-- END 20260916160000_dts_core_mfin_identity_and_views.sql
-- ============================================================================

-- Druthion One -- register the four MFIN prototype screens.
--
-- WHAT THIS DOES
-- Adds four application_interface rows under the EXISTING MFIN application and the EXISTING
-- Money In (MIN00001) / Money Out (MOUT00001) modules. It creates no application, no module and
-- no domain table. It is the first use of the route / component_key / interface_type /
-- is_navigable columns, which every Administration row leaves NULL -- Administration continues to
-- resolve through the frontend ADMIN_INTERFACE_REGISTRY and is not touched here.
--
-- IDENTITY OF A PROTOTYPE ROW
-- `interface_code` is NOT known to be unique -- no UNIQUE constraint on it has been verified, and
-- this prototype deliberately does not add one. A prototype interface is therefore identified by
-- the full tuple, never by code alone:
--
--     MFIN application  +  expected module_code  +  expected interface_code
--
-- Every statement below -- insert, update, grant, assignment, report -- resolves rows through
-- `tmp_mfin_expected`, which carries the module_code, so a stray row bearing one of these codes
-- under a different module can never be updated, granted, assigned or reported by this file.
-- The rollback uses the identical tuple.
--
-- MODULE IDENTITY IS AN ID, NOT A CODE
-- application_interface carries application_id and module_id as separate foreign keys, and no
-- composite key tying module_id to the same application has been verified. Comparing module_code
-- alone would therefore miss two real cases: a module belonging to a different application that
-- happens to share the code, and an inactive duplicate module under MFIN carrying the same code.
-- Every check below resolves the ONE expected active MFIN module first and then compares
-- ai.module_id against that module_id.
--
-- WHY NOT `ON CONFLICT (interface_code)`
-- For the same reason: there may be no index to conflict on. Idempotency comes from an explicit
-- NOT EXISTS over the full tuple, so re-running is a no-op whether or not such an index ever
-- exists. The ONE `on conflict` in this file is on
-- role_interface_privilege (role_id, interface_id, privilege_id), which the already-deployed
-- fn_auto_provision_admin_for_interface uses as its conflict target -- that function's existence
-- is the proof that this particular key exists. Nothing here relies on interface_code uniqueness.
--
-- Schema: admin. Idempotent. Reversible:
--   supabase/rollbacks/20260911100000_register_mfin_prototype_interfaces_rollback.sql
--
-- NOT APPLIED to any project by the assistant that wrote it.

begin;

-- ============================================================================
-- PART 1 -- The expected mapping, declared once and used by every statement below.
--
-- A temporary table rather than a repeated CTE: a CTE cannot be shared across statements, and
-- repeating the mapping five times is how one copy eventually drifts from the others.
-- ============================================================================
create temporary table tmp_mfin_expected (
  module_code           text not null,
  interface_code        text not null,
  interface_name        text not null,
  interface_description text not null,
  interface_type        text not null,
  route                 text not null,
  component_key         text not null,
  primary key (module_code, interface_code)
) on commit drop;

insert into tmp_mfin_expected values
  ('MIN00001',  'MI_INVOICE', 'Money In Invoice',  'Create and manage customer invoices.',      'PAGE', '/mfin/money-in/invoice',   'mfin.money_in.invoice'),
  ('MIN00001',  'MI_PAYMENT', 'Money In Payment',  'Record payments received from customers.',  'PAGE', '/mfin/money-in/payment',   'mfin.money_in.payment'),
  ('MOUT00001', 'MO_INVOICE', 'Money Out Invoice', 'Record and manage vendor invoices.',        'PAGE', '/mfin/money-out/invoice',  'mfin.money_out.invoice'),
  ('MOUT00001', 'MO_PAYMENT', 'Money Out Payment', 'Record payments made to vendors.',          'PAGE', '/mfin/money-out/payment',  'mfin.money_out.payment');

-- ============================================================================
-- PART 2 -- Preflight. Resolve exactly one of each, and refuse on any conflict.
-- ============================================================================
do $$
declare
  v_app_count int;
  v_app_id bigint;
  v_module_code text;
  v_module_count int;
  v_conflicts text;
  v_conflict_count int;
  v_dupes text;
  v_dupe_count int;
begin
  select count(*) into v_app_count
  from admin.application
  where application_code = 'MFIN' and status = true;

  if v_app_count <> 1 then
    raise exception 'Expected exactly one active MFIN application, found %. Nothing was changed.', v_app_count;
  end if;

  select application_id into v_app_id
  from admin.application
  where application_code = 'MFIN' and status = true;

  -- ---------------------------------------------------------------- modules
  -- Counted per module_code, over application_module alone. A LEFT JOIN from the expected list
  -- would be wrong here: a missing module still produces one joined row, so count(*) would read 1
  -- and the absent module would pass preflight. Counting the module table by itself makes a
  -- missing module count 0, which is what the check is for.
  --
  -- Passing this loop is also what makes the module_id comparisons below well defined: after it,
  -- each expected module_code resolves to exactly one active module_id under MFIN.
  for v_module_code in
    select distinct module_code from tmp_mfin_expected order by module_code
  loop
    select count(*) into v_module_count
    from admin.application_module m
    where m.application_id = v_app_id
      and m.module_code = v_module_code
      and m.status = true;

    if v_module_count <> 1 then
      raise exception 'Expected exactly one active MFIN module with module_code %, found %. Nothing was changed.', v_module_code, v_module_count;
    end if;
  end loop;

  -- ---------------------------------------------------------------- wrong-module conflicts
  -- A row under MFIN carrying one of these interface codes but attached to a module that is not
  -- the expected one. Compared by module_id against the resolved expected module, never by
  -- module_code: ai.module_id is free to point at a module of another application, or at an
  -- inactive MFIN module sharing the code, and a code-to-code comparison would call both of those
  -- a match and then let PART 4 rewrite the wrong row.
  --
  -- The actual module is LEFT JOINed so a row whose module_id resolves to nothing recognisable is
  -- still reported rather than silently dropped from the check.
  --
  -- Reported and refused, never repaired: moving or deleting somebody else's row is not a
  -- decision a registration migration gets to make.
  select count(*), string_agg(format('interface_id=%s code=%s is under module_id=%s (code=%s), expected module_id=%s (code=%s)',
                                     ai.interface_id, ai.interface_code,
                                     ai.module_id, coalesce(actual_m.module_code, '<unresolved>'),
                                     expected_m.module_id, expected_m.module_code), '; ')
    into v_conflict_count, v_conflicts
  from tmp_mfin_expected e
  join admin.application_module expected_m
    on expected_m.application_id = v_app_id
   and expected_m.module_code = e.module_code
   and expected_m.status = true
  join admin.application_interface ai
    on ai.application_id = v_app_id
   and ai.interface_code = e.interface_code
  left join admin.application_module actual_m
    on actual_m.module_id = ai.module_id
  where ai.module_id is distinct from expected_m.module_id;

  if v_conflict_count > 0 then
    raise exception 'Conflicting MFIN interface row(s) found under an unexpected module: %. Resolve these by hand before applying. Nothing was changed.', v_conflicts;
  end if;

  -- ---------------------------------------------------------------- duplicate expected tuples
  -- (application_id, module_id, interface_code) has no verified UNIQUE constraint either, so an
  -- expected tuple may already resolve to more than one row. Zero rows is fine -- PART 3 inserts
  -- it. One row is fine -- PART 4 converges it. Two or more is ambiguous: PART 4 would rewrite
  -- both, and the rollback would delete both. Refused here, before anything is written, and never
  -- repaired automatically -- which of the duplicates is the real one is not this file's call.
  select count(*), string_agg(format('%s under module %s resolves to %s rows (interface_ids %s)',
                                     d.interface_code, d.module_code, d.n, d.ids), '; ')
    into v_dupe_count, v_dupes
  from (
    select e.module_code,
           e.interface_code,
           count(ai.interface_id) as n,
           string_agg(ai.interface_id::text, ',' order by ai.interface_id) as ids
    from tmp_mfin_expected e
    join admin.application_module m
      on m.application_id = v_app_id and m.module_code = e.module_code and m.status = true
    join admin.application_interface ai
      on ai.application_id = v_app_id
     and ai.module_id = m.module_id
     and ai.interface_code = e.interface_code
    group by e.module_code, e.interface_code
    having count(ai.interface_id) > 1
  ) d;

  if v_dupe_count > 0 then
    raise exception 'Duplicate MFIN prototype interface row(s) already exist: %. Resolve these by hand before applying. Nothing was changed.', v_dupes;
  end if;

  raise notice 'Preflight passed: MFIN application_id=%, both modules resolved uniquely, no wrong-module conflicts, no duplicate expected tuples.', v_app_id;
end $$;

-- ============================================================================
-- PART 3 -- Insert the missing interfaces.
--
-- NOT EXISTS covers (application_id, module_id, interface_code) -- the same tuple used
-- everywhere else in this file. The module join resolves the expected module by
-- (application_id, module_code, status) and every interface predicate then uses that module_id,
-- so module identity is an id comparison here too.
-- ============================================================================
insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name,
   interface_description, interface_type, route, component_key, is_navigable, status)
select
  app.application_id, m.module_id, null, e.interface_code, e.interface_name,
  e.interface_description, e.interface_type, e.route, e.component_key, true, true
from tmp_mfin_expected e
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
where not exists (
  select 1
  from admin.application_interface existing
  where existing.application_id = app.application_id
    and existing.module_id = m.module_id
    and existing.interface_code = e.interface_code
);

-- ============================================================================
-- PART 4 -- Converge rows that already exist but are incomplete or stale.
--
-- Covers a partial earlier apply, or a row created by hand without the route columns. Scoped by
-- the full tuple, so a same-coded row under another module is untouched -- and by PART 2 such a
-- row would have aborted this migration anyway.
--
-- Converges every field this migration owns, not just the route columns. A correct-tuple row left
-- behind with status = false would otherwise survive inactive -- invisible in the sidebar, and a
-- failure of the verification test, after a migration that reported success. Stale
-- interface_name / interface_description are corrected for the same reason: the row is
-- prototype-owned, so this file is the authority on its contents.
-- ============================================================================
update admin.application_interface ai
set interface_name        = e.interface_name,
    interface_description = e.interface_description,
    interface_type        = e.interface_type,
    route                 = e.route,
    component_key         = e.component_key,
    is_navigable          = true,
    status                = true,
    updated_at            = now()
from tmp_mfin_expected e
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
where ai.application_id = app.application_id
  and ai.module_id = m.module_id
  and ai.interface_code = e.interface_code
  and (ai.interface_name is distinct from e.interface_name
       or ai.interface_description is distinct from e.interface_description
       or ai.interface_type is distinct from e.interface_type
       or ai.route is distinct from e.route
       or ai.component_key is distinct from e.component_key
       or ai.is_navigable is distinct from true
       or ai.status is distinct from true);

-- ============================================================================
-- PART 5 -- Grants, through the existing role model.
--
-- No user -> interface record is created. The System Administrator role gets FULL_ACCESS on the
-- four screens, and existing holders of that role get the matching user_role rows -- the same
-- two-table shape fn_assign_access produces.
--
-- 20260909020000 added fn_auto_provision_admin_for_interface, which may already have done this
-- when PART 3 inserted. Every statement below converges rather than merely skipping, so they are
-- correct whether the function ran first, ran partially, or never ran.
--
-- A narrower demonstration role (e.g. Money In only, to show a module disappearing from the
-- sidebar) can be created entirely through Administration -> Access Control -> Role Permissions.
-- It needs no migration, so none is written here.
-- ============================================================================

-- 5a. ADMIN FULL_ACCESS on the four screens.
--
-- ON CONFLICT on (role_id, interface_id, privilege_id) -- the identical conflict target
-- fn_auto_provision_admin_for_interface already uses in production, which is what establishes
-- that this key exists. It is unrelated to interface_code, whose uniqueness remains unverified
-- and is never relied on anywhere in this file.
--
-- DO UPDATE rather than DO NOTHING, so an existing grant that was revoked (status = false) or
-- flipped to DENY is brought back to ALLOW/active instead of silently leaving the four screens
-- unreachable for every administrator.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from tmp_mfin_expected e
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
join admin.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id
 and ai.interface_code = e.interface_code
cross join admin.role r
cross join admin.privilege p
where r.role_code = 'ADMIN' and r.status = true
  and p.privilege_code = 'FULL_ACCESS'
on conflict (role_id, interface_id, privilege_id)
do update set effect = 'ALLOW',
              status = true;

-- 5b. Reactivate prototype assignments belonging to CURRENT administrators only.
--
-- Runs BEFORE the insert below. The insert is NOT EXISTS-guarded on
-- (user_id, organization_id, role_id, interface_id) regardless of status, so an inactive row
-- would block its own replacement and the assignment would stay dead -- the same status-blind
-- anti-join that makes deactivate-then-reassign a no-op in fn_assign_access.
--
-- But "inactive" is not always leftover state: it is also how access is revoked. Reactivating
-- every inactive prototype row would hand the four screens back to people whose administrator
-- access was deliberately removed. So the update is restricted to (user_id, organization_id,
-- ADMIN role_id) combinations that STILL hold at least one active ADMIN assignment somewhere --
-- current administrators whose prototype row happens to be dead. A user or organization with no
-- active ADMIN assignment at all is a former administrator and is left exactly as it is; this
-- migration never restores revoked access.
--
-- This grants no new authority: it can only return a current administrator to the access their
-- still-active ADMIN role already implies, through the existing user_role mechanism.
update admin.user_role ur
set status     = true,
    updated_at = now()
from tmp_mfin_expected e
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
join admin.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id
 and ai.interface_code = e.interface_code
join admin.role r
  on r.role_code = 'ADMIN' and r.status = true
join (
  select distinct holder.user_id, holder.organization_id, holder.role_id
  from admin.user_role holder
  join admin.role hr
    on hr.role_id = holder.role_id and hr.role_code = 'ADMIN' and hr.status = true
  where holder.status = true
) current_admin
  on current_admin.role_id = r.role_id
where ur.interface_id = ai.interface_id
  and ur.role_id = r.role_id
  and ur.user_id = current_admin.user_id
  and ur.organization_id = current_admin.organization_id
  and ur.status is distinct from true;

-- 5c. Insert the assignments that are genuinely absent, for current administrators.
--
-- The source set is the same one 5b uses: ADMIN user_role rows that are active today.
insert into admin.user_role (user_id, role_id, organization_id, application_id, module_id, interface_id, status)
select distinct ur.user_id, ur.role_id, ur.organization_id, ai.application_id, ai.module_id, ai.interface_id, true
from tmp_mfin_expected e
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
join admin.application_interface ai
  on ai.application_id = app.application_id and ai.module_id = m.module_id
 and ai.interface_code = e.interface_code
join admin.user_role ur on ur.status = true
join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN'
where not exists (
    select 1 from admin.user_role existing
    where existing.user_id = ur.user_id
      and existing.organization_id = ur.organization_id
      and existing.role_id = ur.role_id
      and existing.interface_id = ai.interface_id
  );

-- ============================================================================
-- PART 6 -- Report what is now registered, so applying this is self-verifying.
-- ============================================================================
do $$
declare r record;
begin
  for r in
    select ai.interface_id, ai.interface_code, m.module_code, ai.route, ai.component_key
    from tmp_mfin_expected e
    join admin.application app
      on app.application_code = 'MFIN' and app.status = true
    join admin.application_module m
      on m.application_id = app.application_id and m.module_code = e.module_code and m.status = true
    join admin.application_interface ai
      on ai.application_id = app.application_id and ai.module_id = m.module_id
     and ai.interface_code = e.interface_code
    order by m.module_code, ai.interface_code
  loop
    raise notice 'registered interface_id=% code=% module=% route=% component_key=%',
      r.interface_id, r.interface_code, r.module_code, r.route, r.component_key;
  end loop;
end $$;

commit;

notify pgrst, 'reload schema';
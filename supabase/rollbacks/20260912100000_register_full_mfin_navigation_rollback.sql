-- Rollback for 20260912100000_register_full_mfin_navigation.sql
--
-- ============================================================================
-- WHAT THIS UNDOES, AND WHAT IT DELIBERATELY DOES NOT
-- ============================================================================
-- The forward migration did four separable things. This file reverses three of them and
-- refuses to guess at the fourth.
--
--   1. RENAMED three modules in place       -> renamed back, same module_id
--   2. CONVERTED four interfaces in place   -> converted back, same interface_id
--   3. CREATED four modules, four GROUPs
--      and thirty-one pages                 -> deleted, with their grants
--   4. SET is_navigable = false on
--      CUSTOMERS and VENDORS                -> restored to true
--
-- ⚠️ COA APPEARS NOWHERE IN THIS FILE, AND THAT IS THE POINT. The forward migration does not
--    touch module_id 5, so this one has nothing to restore. MFIN_ACCOUNTING is a module the
--    forward migration CREATED, so rolling back deletes it -- it is not renamed back to COA,
--    because it never was COA. Adding COA to any table below would make this rollback write to
--    a module the migration it reverses never wrote to, which is not a rollback.
--
-- ⚠️ IT DELETES ONLY WHAT THE FORWARD MIGRATION CREATED. The four converted interfaces and the
--    four renamed modules pre-date it; deleting them would destroy rows and grants that existed
--    before it ran. They are renamed back instead, keeping every primary key.
--
-- ⚠️ IT NEVER MATCHES BY interface_code ALONE. Neither interface_code nor module_code is known
--    to be unique. Every statement resolves through the same tuple the forward migration used:
--
--        MFIN application_id  +  module_id  +  interface_code
--
--    A row bearing one of these codes under some other application or module is not ours and is
--    not touched.
--
-- ⚠️ IT REFUSES ON AMBIGUOUS CARDINALITY. If a code this file would delete or rename back
--    resolves to more than one row, nothing is changed and the offending rows are named. A
--    rollback that guesses is worse than a rollback that stops.
--
-- ============================================================================
-- WHAT SURVIVES A ROLLBACK, ON PURPOSE
-- ============================================================================
-- · COA (module_id 5). Never written by the forward migration, never written here. Empty of
--   interfaces and assignments, and left exactly that way.
--
-- · CUSTOMERS and VENDORS. The forward migration only flipped one boolean on them; this
--   restores that boolean. Their rows, grants and the RLS policies that depend on them are as
--   Havi's 20260911133000 left them, before and after.
--
-- · Grants on the four converted interfaces. Their interface_ids never changed, so their
--   role_interface_privilege and user_role rows were never disturbed and need no repair.
--
-- · Any grant an operator added by hand to a deleted interface. It goes with the interface,
--   because a grant pointing at a deleted interface_id is a foreign key violation, not a
--   preference. That is the one unavoidable loss and it is confined to rows created after the
--   forward migration ran.
--
-- Schema: admin. Idempotent: re-running after a successful rollback is a no-op.
--
--   psql "<session pooler connection string>" -v ON_ERROR_STOP=1 \
--     -f 20260912100000_register_full_mfin_navigation_rollback.sql

begin;

-- ============================================================================
-- PART 1 -- The same mapping the forward migration declared, read backwards.
-- ============================================================================

create temporary table tmp_rb_module (
  module_code        text primary key,   -- canonical, as the forward migration left it
  legacy_code        text,               -- null when the forward migration CREATED this module
  legacy_name        text,               -- what to restore the name to; null when created
  legacy_description text,
  legacy_order       integer
) on commit drop;

-- ⚠️ THESE VALUES ARE CITED, NOT GUESSED -- AND WHERE NOTHING CAN BE CITED, NOTHING IS WRITTEN.
--
--    display_order: taken from 20260911133000_register_mfin_parties.sql, which sets exactly
--    'ADMIN then 10, MIN00001 then 20, MOUT00001 then 30' on the three modules this file renames
--    back. That migration is the last thing to write them before 20260912100000, so those three
--    numbers are the true pre-migration state, not a reconstruction.
--
--    module_name / module_description: NULL means "leave whatever is there" -- not an omission,
--    but the statement that this file does not know the value and will not invent one. The three
--    names that ARE given are given because the forward migration wrote the identical string
--    back, so restoring them changes nothing and cannot be wrong.
-- ⚠️ MFIN_ACCOUNTING has legacy_code null -- it is DELETED, not renamed to COA. COA is a
--    separate, untouched module that the forward migration never wrote to.
insert into tmp_rb_module values
  ('MFIN_DASHBOARD',  null,        null,             null, null),
  ('MFIN_MONEY_IN',   'MIN00001',  'Money In',       null, 20),
  ('MFIN_MONEY_OUT',  'MOUT00001', 'Money Out',      null, 30),
  ('MFIN_ACCOUNTING', null,        null,             null, null),
  ('MFIN_REPORTING',  null,        null,             null, null),
  ('MFIN_DOCUMENTS',  null,        null,             null, null),
  ('MFIN_ADMIN',      'ADMIN',     'Administration', null, 10);

create temporary table tmp_rb_interface (
  module_code    text not null,
  interface_code text primary key,   -- canonical, as the forward migration left it
  legacy_code    text,               -- null when the forward migration CREATED this interface
  legacy_name    text,
  legacy_route   text,
  legacy_key     text
) on commit drop;

-- The four converted in place: renamed back, never deleted.
insert into tmp_rb_interface values
  ('MFIN_MONEY_IN',  'MFIN_MI_INVOICE', 'MI_INVOICE', 'Money In Invoice',  '/mfin/money-in/invoice',  'mfin.money_in.invoice'),
  ('MFIN_MONEY_IN',  'MFIN_MI_PAYMENT', 'MI_PAYMENT', 'Money In Payment',  '/mfin/money-in/payment',  'mfin.money_in.payment'),
  ('MFIN_MONEY_OUT', 'MFIN_MO_INVOICE', 'MO_INVOICE', 'Money Out Invoice', '/mfin/money-out/invoice', 'mfin.money_out.invoice'),
  ('MFIN_MONEY_OUT', 'MFIN_MO_PAYMENT', 'MO_PAYMENT', 'Money Out Payment', '/mfin/money-out/payment', 'mfin.money_out.payment');

-- Everything the forward migration created: deleted.
insert into tmp_rb_interface (module_code, interface_code) values
  ('MFIN_DASHBOARD',  'MFIN_DASHBOARD'),
  ('MFIN_MONEY_IN',   'MFIN_MI_CUSTOMER'),
  ('MFIN_MONEY_IN',   'MFIN_MI_RECEIPT'),
  ('MFIN_MONEY_IN',   'MFIN_MI_COLLECTIONS'),
  ('MFIN_MONEY_OUT',  'MFIN_MO_VENDOR'),
  ('MFIN_MONEY_OUT',  'MFIN_MO_RECEIPT'),
  ('MFIN_MONEY_OUT',  'MFIN_MO_EXPENSE'),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_JOURNAL'),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_BATCH'),
  ('MFIN_ACCOUNTING', 'MFIN_ACC_LEDGER'),
  ('MFIN_REPORTING',  'MFIN_RPT_TB'),
  ('MFIN_REPORTING',  'MFIN_RPT_BS'),
  ('MFIN_REPORTING',  'MFIN_RPT_IS'),
  ('MFIN_REPORTING',  'MFIN_RPT_AR'),
  ('MFIN_REPORTING',  'MFIN_RPT_AP'),
  ('MFIN_REPORTING',  'MFIN_RPT_MARGIN'),
  ('MFIN_DOCUMENTS',  'MFIN_DOC_VAULT'),
  -- Administration: the four GROUP headings and their fourteen pages. Pages are deleted before
  -- headings by PART 4, because parent_interface_id references the heading.
  ('MFIN_ADMIN',      'MFIN_ADM_GRP_DELIVERY'),
  ('MFIN_ADMIN',      'MFIN_ADM_GRP_ACCOUNTING'),
  ('MFIN_ADMIN',      'MFIN_ADM_GRP_TAX'),
  ('MFIN_ADMIN',      'MFIN_ADM_GRP_FINANCE'),
  ('MFIN_ADMIN',      'MFIN_ADM_PROJECT'),
  ('MFIN_ADMIN',      'MFIN_ADM_ENTITY'),
  ('MFIN_ADMIN',      'MFIN_ADM_LOCATION'),
  ('MFIN_ADMIN',      'MFIN_ADM_BOOK'),
  ('MFIN_ADMIN',      'MFIN_ADM_COA'),
  ('MFIN_ADMIN',      'MFIN_ADM_PERIOD'),
  ('MFIN_ADMIN',      'MFIN_ADM_TAX_REGIME'),
  ('MFIN_ADMIN',      'MFIN_ADM_TAX_JURIS'),
  ('MFIN_ADMIN',      'MFIN_ADM_TAX_CAT'),
  ('MFIN_ADMIN',      'MFIN_ADM_TAX_RATE'),
  ('MFIN_ADMIN',      'MFIN_ADM_CURRENCY'),
  ('MFIN_ADMIN',      'MFIN_ADM_PAYTERM'),
  ('MFIN_ADMIN',      'MFIN_ADM_CODELIST'),
  ('MFIN_ADMIN',      'MFIN_ADM_SEQUENCE');

-- ============================================================================
-- PART 2 -- Preflight. Refuse on any ambiguity, before anything is written.
-- ============================================================================
do $$
declare
  v_app_id bigint;
  v_count int;
  v_detail text;
  r record;
begin
  select count(*) into v_count
  from admin.application where application_code = 'MFIN' and status = true;
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN application, found %. Nothing was changed.', v_count;
  end if;
  select application_id into v_app_id
  from admin.application where application_code = 'MFIN' and status = true;

  -- Each canonical module must resolve to at most one active row, and -- for the four this file
  -- renames back -- the legacy code must be free, or the rename collides.
  for r in
    select t.module_code, t.legacy_code,
           (select count(*) from admin.application_module m
             where m.application_id = v_app_id and m.status = true and m.module_code = t.module_code) as canonical_n,
           (select count(*) from admin.application_module m
             where t.legacy_code is not null and m.application_id = v_app_id and m.status = true
               and m.module_code = t.legacy_code) as legacy_n
    from tmp_rb_module t
  loop
    if r.canonical_n > 1 then
      raise exception 'Module % resolves to % active MFIN rows. Rollback refuses to guess which to touch. Nothing was changed.', r.module_code, r.canonical_n;
    end if;
    if r.legacy_n > 0 and r.canonical_n > 0 then
      raise exception 'Cannot rename % back to %: a row already carries the legacy code. Resolve by hand. Nothing was changed.', r.module_code, r.legacy_code;
    end if;
  end loop;

  -- Each interface this file touches must resolve to at most one row under its module.
  for r in
    select t.interface_code, t.legacy_code, t.module_code, m.module_id,
           (select count(*) from admin.application_interface ai
             where ai.application_id = v_app_id and ai.module_id = m.module_id
               and ai.interface_code = t.interface_code) as n
    from tmp_rb_interface t
    join admin.application_module m
      on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  loop
    if r.n > 1 then
      raise exception 'Interface % resolves to % rows under module %. Rollback refuses to delete or rename ambiguously. Nothing was changed.', r.interface_code, r.n, r.module_code;
    end if;
  end loop;

  -- The four rename-backs need their legacy code free under the same module.
  select count(*), string_agg(format('%s already exists under module %s', t.legacy_code, t.module_code), '; ')
    into v_count, v_detail
  from tmp_rb_interface t
  join admin.application_module m
    on m.application_id = v_app_id and m.status = true and m.module_code = t.module_code
  join admin.application_interface ai
    on ai.application_id = v_app_id and ai.module_id = m.module_id and ai.interface_code = t.legacy_code
  where t.legacy_code is not null;

  if v_count > 0 then
    raise exception 'Cannot convert interfaces back: %. Nothing was changed.', v_detail;
  end if;

  raise notice 'Rollback preflight passed for MFIN application_id=%.', v_app_id;
end $$;

-- ============================================================================
-- PART 3 -- Restore CUSTOMERS / VENDORS navigability.
--
-- The only thing the forward migration did to them, and therefore the only thing undone. Their
-- rows, grants and RLS dependencies are untouched here as they were there.
-- ============================================================================
update admin.application_interface ai
set is_navigable = true, updated_at = now()
from admin.application app
where app.application_code = 'MFIN' and app.status = true
  and ai.application_id = app.application_id
  and ai.interface_code in ('CUSTOMERS', 'VENDORS')
  and ai.is_navigable is distinct from true;

-- ============================================================================
-- PART 4 -- Delete the created interfaces, children before parents, grants before rows.
--
-- Order matters twice over: user_role and role_interface_privilege reference interface_id, and
-- a GROUP heading is referenced by its children's parent_interface_id.
-- ============================================================================

-- 4a. Assignments. Scoped through the full tuple, never by code alone.
delete from admin.user_role ur
using admin.application_interface ai,
      admin.application_module m,
      admin.application app,
      tmp_rb_interface t
where app.application_code = 'MFIN' and app.status = true
  and m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
  and ai.application_id = app.application_id and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code
  and t.legacy_code is null
  and ur.interface_id = ai.interface_id;

-- 4b. Role grants, including the ones trg_auto_provision_admin_for_interface wrote on insert.
delete from admin.role_interface_privilege rip
using admin.application_interface ai,
      admin.application_module m,
      admin.application app,
      tmp_rb_interface t
where app.application_code = 'MFIN' and app.status = true
  and m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
  and ai.application_id = app.application_id and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code
  and t.legacy_code is null
  and rip.interface_id = ai.interface_id;

-- 4c. The child pages. Deleted first so no parent_interface_id still points at a heading.
delete from admin.application_interface ai
using admin.application_module m,
      admin.application app,
      tmp_rb_interface t
where app.application_code = 'MFIN' and app.status = true
  and m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
  and ai.application_id = app.application_id and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code
  and t.legacy_code is null
  and ai.interface_type = 'PAGE';

-- 4d. The four GROUP headings, now childless.
delete from admin.application_interface ai
using admin.application_module m,
      admin.application app,
      tmp_rb_interface t
where app.application_code = 'MFIN' and app.status = true
  and m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
  and ai.application_id = app.application_id and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code
  and t.legacy_code is null
  and ai.interface_type = 'GROUP';

-- ============================================================================
-- PART 5 -- Convert the four prototype interfaces back, IN PLACE.
--
-- Same reasoning as the forward migration, in reverse: the interface_id is what every grant
-- points at, so this is an UPDATE and never a delete-and-reinsert.
-- ============================================================================
update admin.application_interface ai
set interface_code = t.legacy_code,
    interface_name = t.legacy_name,
    route          = t.legacy_route,
    component_key  = t.legacy_key,
    interface_type = 'PAGE',
    is_navigable   = true,
    status         = true,
    parent_interface_id = null,
    updated_at     = now()
from tmp_rb_interface t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
join admin.application_module m
  on m.application_id = app.application_id and m.module_code = t.module_code and m.status = true
where t.legacy_code is not null
  and ai.application_id = app.application_id
  and ai.module_id = m.module_id
  and ai.interface_code = t.interface_code;

-- ============================================================================
-- PART 6 -- Modules: delete the created ones, rename the renamed ones back.
--
-- Deletion runs first and is guarded: a module that still owns any interface is NOT deleted, it
-- is reported. That guard is what stops this file from orphaning a screen an operator added to
-- Reporting or Documents after the forward migration ran.
-- ============================================================================
do $$
declare
  v_app_id bigint;
  v_detail text;
  v_count int;
begin
  select application_id into v_app_id
  from admin.application where application_code = 'MFIN' and status = true;

  select count(*), string_agg(format('%s still owns %s interface(s)', m.module_code, x.n), '; ')
    into v_count, v_detail
  from tmp_rb_module t
  join admin.application_module m
    on m.application_id = v_app_id and m.module_code = t.module_code and m.status = true
  cross join lateral (
    select count(*) as n from admin.application_interface ai where ai.module_id = m.module_id
  ) x
  where t.legacy_code is null and x.n > 0;

  if v_count > 0 then
    raise exception 'Refusing to delete module(s) that still own interfaces: %. Remove or re-home those interfaces first. Nothing was changed.', v_detail;
  end if;
end $$;

delete from admin.application_module m
using admin.application app, tmp_rb_module t
where app.application_code = 'MFIN' and app.status = true
  and m.application_id = app.application_id
  and m.module_code = t.module_code
  and t.legacy_code is null;

-- ⚠️ coalesce, not assignment: a null legacy_name/legacy_description means this file does not
--    know the pre-migration value and must leave the current one alone. See PART 1.
update admin.application_module m
set module_code        = t.legacy_code,
    module_name        = coalesce(t.legacy_name, m.module_name),
    module_description = coalesce(t.legacy_description, m.module_description),
    display_order      = t.legacy_order,
    updated_at         = now()
from tmp_rb_module t
join admin.application app
  on app.application_code = 'MFIN' and app.status = true
where t.legacy_code is not null
  and m.application_id = app.application_id
  and m.module_code = t.module_code
  and m.status = true;

-- ============================================================================
-- PART 7 -- Report.
-- ============================================================================
do $$
declare r record;
begin
  raise notice '--- MFIN full navigation registration rolled back ---';
  raise notice 'NOTE  the three renamed modules have their codes and display_order restored exactly.';
  raise notice '      Legacy COA was never written by the forward migration and is not written here.';
  for r in
    select m.module_code, m.module_name, m.display_order,
           (select count(*) from admin.application_interface ai where ai.module_id = m.module_id) as interfaces
    from admin.application_module m
    join admin.application app on app.application_id = m.application_id
    where app.application_code = 'MFIN' and app.status = true and m.status = true
    order by m.display_order, m.module_code
  loop
    raise notice '  module % ("%") order=% interfaces=%', r.module_code, r.module_name, r.display_order, r.interfaces;
  end loop;
end $$;

commit;

notify pgrst, 'reload schema';

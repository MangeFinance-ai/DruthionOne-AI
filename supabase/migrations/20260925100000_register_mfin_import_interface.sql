-- Druthion One — register the MFIN Import page as an application_interface.
-- Forward-only. Rollback: supabase/rollbacks/20260925100000_register_mfin_import_interface_rollback.sql
--
-- ============================================================================
-- WHY THIS EXISTS
-- ============================================================================
-- IMPORT-1 builds an Import screen for MFIN Administration. CLAUDE.md rule 2 is
-- explicit about what makes a screen reachable:
--
--     "A tab, menu entry or route appears ONLY because a database row grants it.
--      There is no hardcoded menu anywhere... If a screen looks emptier than a
--      design mock, the correct responses are: leave it, or register the
--      interface properly in a new migration."
--
-- So this is that migration. The component itself is already in the frozen
-- allowlist (`mfin-component-registry.ts`) under the key `mfin.administration.import`;
-- without the row below, that key is registered and reachable from nowhere,
-- which is the correct failure rather than a bug.
--
-- ⚠️ NOT APPLIED. IMPORT-1 is a frontend stage and the brief forbids touching the
--    database. Run it when the Import screen is to be turned on; nothing else in
--    IMPORT-1 depends on it having run.
--
-- ============================================================================
-- WHAT THIS FILE DOES
-- ============================================================================
--   PART 1  Preflight — refuses if MFIN, its Administration module or the
--           Accounting Setup group is missing, naming which.
--   PART 2  One PAGE interface, MFIN_ADM_IMPORT, under the same Administration
--           group the other setup pages live in.
--   PART 3  Grants the System Administrator role FULL_ACCESS on it, by role_code.
--   PART 4  Closing assertions.
--
-- ⚠️ IT REGISTERS A PAGE AND NOTHING ELSE. No table, no RPC, no policy, no
--    business data. Import writes through the gateways the Customer, Vendor and
--    Project screens already use, so it needs no privilege those screens do not
--    already have — and a user who cannot create a customer by hand cannot
--    create one by import either, because the same RLS policy decides both.
--
-- Schema: admin. Idempotent. Transactional.

begin;

-- ============================================================================
-- PART 1 — Preflight.
-- ============================================================================
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_group_id bigint;
begin
  select application_id into v_application_id
  from admin.application where application_code = 'MFIN' and status = true;
  if v_application_id is null then
    raise exception 'The MFIN application row is missing or inactive. Nothing was changed.';
  end if;

  select module_id into v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;
  if v_module_id is null then
    raise exception 'MFIN has no active MFIN_ADMIN module. Apply 20260912100000_register_full_mfin_navigation.sql first. Nothing was changed.';
  end if;

  select interface_id into v_group_id
  from admin.application_interface
  where application_id = v_application_id and module_id = v_module_id
    and interface_code = 'MFIN_ADM_GRP_ACCOUNTING' and status = true;
  if v_group_id is null then
    raise exception 'The MFIN_ADM_GRP_ACCOUNTING group is missing. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 2 — The page.
-- ============================================================================
-- ⚠️ display_order 60 puts it after Fiscal & Periods (50) in Accounting Setup.
--    Import is a setup activity: it is how a new organization's books get their
--    customers and vendors, which is the same part of the product where the
--    chart and the calendar are created.
do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_group_id bigint;
begin
  select application_id into v_application_id
  from admin.application where application_code = 'MFIN' and status = true;

  select module_id into v_module_id
  from admin.application_module
  where application_id = v_application_id and module_code = 'MFIN_ADMIN' and status = true;

  select interface_id into v_group_id
  from admin.application_interface
  where application_id = v_application_id and module_id = v_module_id
    and interface_code = 'MFIN_ADM_GRP_ACCOUNTING' and status = true;

  insert into admin.application_interface
    (application_id, module_id, parent_interface_id, interface_code, interface_name,
     interface_description, interface_type, route, component_key, is_navigable, display_order, status)
  select v_application_id, v_module_id, v_group_id, 'MFIN_ADM_IMPORT', 'Import',
         'Bring customers, vendors and projects in from a spreadsheet.',
         'PAGE', '/mfin/administration/import', 'mfin.administration.import', true, 60, true
  where not exists (
    select 1 from admin.application_interface
    where application_id = v_application_id and module_id = v_module_id
      and interface_code = 'MFIN_ADM_IMPORT');

  update admin.application_interface
  set parent_interface_id = v_group_id, interface_name = 'Import',
      interface_description = 'Bring customers, vendors and projects in from a spreadsheet.',
      interface_type = 'PAGE', route = '/mfin/administration/import',
      component_key = 'mfin.administration.import', is_navigable = true,
      display_order = 60, status = true
  where application_id = v_application_id and module_id = v_module_id
    and interface_code = 'MFIN_ADM_IMPORT';
end $$;

-- ============================================================================
-- PART 3 — Grant the System Administrator role FULL_ACCESS, by role_code.
-- ============================================================================
-- ⚠️ BY role_code, NEVER role_name. A display name is editable in the
--    Administration UI; the code is the identity. The same pattern as
--    20260916000000_themes_admin_interface.sql.
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
select r.role_id, ai.interface_id, p.privilege_id, 'ALLOW', true
from admin.role r
join admin.application_interface ai on ai.interface_code = 'MFIN_ADM_IMPORT'
join admin.privilege p on p.privilege_code = 'FULL_ACCESS'
where r.role_code = 'SYSTEM_ADMINISTRATOR'
  and not exists (
    select 1 from admin.role_interface_privilege rip
    where rip.role_id = r.role_id and rip.interface_id = ai.interface_id
      and rip.privilege_id = p.privilege_id);

-- ============================================================================
-- PART 4 — Closing assertions.
-- ============================================================================
do $$
declare v_count int;
begin
  select count(*) into v_count
  from admin.application_interface
  where interface_code = 'MFIN_ADM_IMPORT' and status = true
    and component_key = 'mfin.administration.import'
    and route = '/mfin/administration/import';
  if v_count <> 1 then
    raise exception 'Expected exactly one active MFIN_ADM_IMPORT interface, found %.', v_count;
  end if;
  raise notice 'MFIN_ADM_IMPORT registered at /mfin/administration/import.';
end $$;

commit;

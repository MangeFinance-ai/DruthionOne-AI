-- PROPOSED. APPLY ONLY AFTER THE APP CODE IS DEPLOYED, otherwise the menu shows entries the app cannot render.
-- Payroll build, file 34: the ManageFinance menu row for Run payroll. Records itself in supabase_migrations.schema_migrations as 20261102160000 (name payroll_run_interfaces).
-- Needs file 12 applied (module 26, Payroll) and the app deployed (component key mfin.payroll.run is in the frozen registry). File 31 should be applied first: the wizard reads it.
--
--   MFIN_PAYROLL_RUN  "Run payroll"  PAGE  application 4 (MFIN), module 26 (Payroll), parent none, route /mfin/payroll/run, component_key mfin.payroll.run, navigable, display_order 8
--   (MFIN_MONTHLY_PAYROLL, Pay runs, is order 10 in the same module; Run payroll sits above it).
-- The INSERT shape is file 12's (status true; interface_id from its sequence).
--
-- GRANTS: this file writes none and does NOT assume any fired. Files 24 and 26 are expected to add FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT for MFIN_ADMIN (the application's admin role)
-- when an interface row is inserted; that trigger has been exercised on a stand-in database but never on production. Run 34_payroll_run_interfaces_VERIFY.sql straight after and read what it lists.
-- If MFIN_ADMIN is missing from the row, STOP and report. Do not grant by hand. PAYROLL_ADMIN gets nothing new from this file.
-- Uniqueness: no unique constraint on interface_code, route or component_key is known (migrations 20260911100000 and 20260912100000), so the preflight checks all three itself.

begin;

do $preflight$
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102160000') then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: ledger row 20261102160000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 4 and application_code = 'MFIN' and status = true) then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: application_id 4 (MFIN) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 26 and application_id = 4 and module_code = 'MFIN_PAYROLL' and status = true) then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: module_id 26 (MFIN_PAYROLL, application 4) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and module_id = 26 and application_id = 4) then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: MFIN_MONTHLY_PAYROLL (Pay runs) is missing from module 26. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where interface_code = 'MFIN_PAYROLL_RUN') then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: interface_code MFIN_PAYROLL_RUN already exists. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where route = '/mfin/payroll/run') then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: route /mfin/payroll/run is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where component_key = 'mfin.payroll.run') then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: component_key mfin.payroll.run is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where application_id = 4 and module_id = 26 and parent_interface_id is null and display_order = 8 and status = true) then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: another Payroll page already has display_order 8. Nothing was changed.';
  end if;
end $preflight$;

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
values
  (4, 26, null, 'MFIN_PAYROLL_RUN', 'Run payroll',
   'Check who is ready, create the monthly draft run and review it before approval on Pay runs.',
   true, 'PAGE', '/mfin/payroll/run', 'mfin.payroll.run', true, 8);

do $postcheck$
begin
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_PAYROLL_RUN' and status = true and application_id = 4 and module_id = 26 and interface_type = 'PAGE'
                   and route = '/mfin/payroll/run' and component_key = 'mfin.payroll.run' and is_navigable and parent_interface_id is null and display_order = 8) then
    raise exception 'PAYROLL_RUN_IFACE_DRIFT: postcheck failed, the row is not as specified. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102160000', 'payroll_run_interfaces');

commit;

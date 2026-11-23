-- PROPOSED. APPLY ONLY AFTER THE APP CODE IS DEPLOYED, otherwise the menu shows entries the app cannot render.
-- Payroll build, file 40: the four ManageFinance menu rows for Payroll home, Taxes and statutory, Reports and Setup. Records itself in supabase_migrations.schema_migrations as 20261102220000 (name payroll_pages_interfaces).
-- Needs file 12 applied (module 26, Payroll) and the app deployed (the component keys below are in the frozen registry). Apply files 35 to 39 BEFORE the deploy and this file AFTER it:
-- the screens read the functions those files create, so an applied row with no function behind it would show an entry that cannot load.
--
--   MFIN_PAYROLL_HOME        "Payroll home"           PAGE  application 4 (MFIN), module 26 (Payroll), parent none, route /mfin/payroll, component_key mfin.payroll.home, navigable, display_order 5
--   MFIN_PAYROLL_STATUTORY   "Taxes and statutory"    PAGE  application 4 (MFIN), module 26 (Payroll), parent none, route /mfin/payroll/statutory, component_key mfin.payroll.statutory, navigable, display_order 20
--   MFIN_PAYROLL_REPORTS     "Reports"                PAGE  application 4 (MFIN), module 26 (Payroll), parent none, route /mfin/payroll/reports, component_key mfin.payroll.reports, navigable, display_order 30
--   MFIN_PAYROLL_SETUP       "Setup"                  PAGE  application 4 (MFIN), module 26 (Payroll), parent none, route /mfin/payroll/setup, component_key mfin.payroll.setup, navigable, display_order 40
--   Resulting menu order: Payroll home (5), Run payroll (8), Pay runs (10), Taxes and statutory (20), Reports (30), Setup (40).
-- The INSERT shape is file 34's (status true; interface_id from its sequence).
--
-- GRANTS: this file writes none and does NOT assume any fired. Files 24 and 26 are expected to add FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT for MFIN_ADMIN (the application's admin role)
-- when an interface row is inserted (file 34 was the first real exercise of that trigger on production, and it behaved). Run 40_payroll_pages_interfaces_VERIFY.sql straight after and read what it lists.
-- If MFIN_ADMIN is missing from any of the four rows, STOP and report. Do not grant by hand. WFO_ADMIN, ORG_ADMIN and PAYROLL_ADMIN are expected to hold NOTHING on these rows: a role may hold only screens
-- of its own application (admin.fn_is_valid_role_interface). Organization admins reach every row as MFIN_ADMIN holders.
-- Uniqueness: no unique constraint on interface_code, route or component_key is known, so the preflight checks all three itself, and that the four display orders are free.

begin;

do $preflight$
declare r record;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102220000') then
    raise exception 'PAYROLL_PAGES_IFACE_DRIFT: ledger row 20261102220000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 4 and application_code = 'MFIN' and status = true) then
    raise exception 'PAYROLL_PAGES_IFACE_DRIFT: application_id 4 (MFIN) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 26 and application_id = 4 and module_code = 'MFIN_PAYROLL' and status = true) then
    raise exception 'PAYROLL_PAGES_IFACE_DRIFT: module_id 26 (MFIN_PAYROLL, application 4) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and module_id = 26 and application_id = 4) then
    raise exception 'PAYROLL_PAGES_IFACE_DRIFT: MFIN_MONTHLY_PAYROLL (Pay runs) is missing from module 26. Nothing was changed.';
  end if;
  for r in select * from (values
      ('MFIN_PAYROLL_HOME', '/mfin/payroll', 'mfin.payroll.home', 5),
      ('MFIN_PAYROLL_STATUTORY', '/mfin/payroll/statutory', 'mfin.payroll.statutory', 20),
      ('MFIN_PAYROLL_REPORTS', '/mfin/payroll/reports', 'mfin.payroll.reports', 30),
      ('MFIN_PAYROLL_SETUP', '/mfin/payroll/setup', 'mfin.payroll.setup', 40)
    ) v(code, route, ckey, ord) loop
    if exists (select 1 from admin.application_interface where interface_code = r.code) then
      raise exception 'PAYROLL_PAGES_IFACE_DRIFT: interface_code % already exists. Nothing was changed.', r.code;
    end if;
    if exists (select 1 from admin.application_interface where route = r.route) then
      raise exception 'PAYROLL_PAGES_IFACE_DRIFT: route % is already used. Nothing was changed.', r.route;
    end if;
    if exists (select 1 from admin.application_interface where component_key = r.ckey) then
      raise exception 'PAYROLL_PAGES_IFACE_DRIFT: component_key % is already used. Nothing was changed.', r.ckey;
    end if;
    if exists (select 1 from admin.application_interface where application_id = 4 and module_id = 26 and parent_interface_id is null and display_order = r.ord and status = true) then
      raise exception 'PAYROLL_PAGES_IFACE_DRIFT: another Payroll page already has display_order %. Nothing was changed.', r.ord;
    end if;
  end loop;
end $preflight$;

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
values
  (4, 26, null, 'MFIN_PAYROLL_HOME', 'Payroll home',
   'The next thing to do for payroll, this month''s run, the last approved payroll, the trend and the to-do list.',
   true, 'PAGE', '/mfin/payroll', 'mfin.payroll.home', true, 5),
  (4, 26, null, 'MFIN_PAYROLL_STATUTORY', 'Taxes and statutory',
   'What is owed to each authority from approved runs, and whether it is paid and filed.',
   true, 'PAGE', '/mfin/payroll/statutory', 'mfin.payroll.statutory', true, 20),
  (4, 26, null, 'MFIN_PAYROLL_REPORTS', 'Reports',
   'Payroll reports for a run, as a table with CSV and print, including the bank payment sheet.',
   true, 'PAGE', '/mfin/payroll/reports', 'mfin.payroll.reports', true, 30),
  (4, 26, null, 'MFIN_PAYROLL_SETUP', 'Setup',
   'The company logo for payslips and the pay calendar, with the current state of the other payroll settings.',
   true, 'PAGE', '/mfin/payroll/setup', 'mfin.payroll.setup', true, 40);

do $postcheck$
declare r record;
begin
  for r in select * from (values
      ('MFIN_PAYROLL_HOME', '/mfin/payroll', 'mfin.payroll.home', 5),
      ('MFIN_PAYROLL_STATUTORY', '/mfin/payroll/statutory', 'mfin.payroll.statutory', 20),
      ('MFIN_PAYROLL_REPORTS', '/mfin/payroll/reports', 'mfin.payroll.reports', 30),
      ('MFIN_PAYROLL_SETUP', '/mfin/payroll/setup', 'mfin.payroll.setup', 40)
    ) v(code, route, ckey, ord) loop
    if not exists (select 1 from admin.application_interface where interface_code = r.code and status = true and application_id = 4 and module_id = 26 and interface_type = 'PAGE'
                     and route = r.route and component_key = r.ckey and is_navigable and parent_interface_id is null and display_order = r.ord) then
      raise exception 'PAYROLL_PAGES_IFACE_DRIFT: postcheck failed, % is not as specified. Rolling back.', r.code;
    end if;
  end loop;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102220000', 'payroll_pages_interfaces');

commit;

-- PROPOSED. APPLY ONLY AFTER THE APP CODE IS DEPLOYED, otherwise the menu shows entries the app cannot render.
-- Payroll build, file 29: the three Workforce interface rows behind People > Compensation. Records itself in supabase_migrations.schema_migrations as 20261102120000
-- (name payroll_compensation_interfaces). Needs file 27 applied (the page's functions) and the app deployed (component key wfo.people.compensation is in the frozen registry).
--
--   WFO_HR_COMPENSATION  "Compensation"   PAGE  application 5 (WFO), module 11 (People), parent none, route /wfo/people/compensation, component_key wfo.people.compensation, navigable, display_order 15
--                        (People pages today: Employees 10, Org Chart 20, Onboarding and Offboarding 30, Leave Administration 40, Timesheet Administration 50, Document Compliance 60).
--   WFO_HR_EMP_BANK      "Bank account"   TAB   parent 70 (WFO_HR_EMPLOYEE), display_order 41, no route, not navigable, same module and flags as WFO_HR_EMP_COMPENSATION (133)
--   WFO_HR_EMP_TAX       "Tax profile"    TAB   parent 70 (WFO_HR_EMPLOYEE), display_order 42, same
-- The INSERT shape is file 12's (status true; interface_id from its sequence).
--
-- GRANTS: this file writes none and does NOT assume any fired. Files 24 and 26 are expected to add FULL_ACCESS, PUBLISH, DOWNLOAD, IMPORT and EXPORT for the application's admin roles
-- (WFO_ADMIN and ORG_ADMIN) when an interface row is inserted, but that trigger has never yet run on a real insert. Run 29_payroll_compensation_interfaces_VERIFY.sql straight after and read
-- the privileges it lists for MFIN_ADMIN, WFO_ADMIN and ORG_ADMIN. If WFO_ADMIN or ORG_ADMIN is missing from any of the three rows, STOP and report. Do not grant by hand.
-- HRADMIN and HRMANAGER access is in 30_payroll_compensation_grants_REVIEW.sql, which is not a migration.
--
-- Uniqueness: no unique constraint on interface_code, route or component_key is known to exist (migrations 20260911100000 and 20260912100000 say interface_code uniqueness was never verified), so the
-- preflight checks all three itself.

begin;

do $preflight$
declare
  v_parent record;
  v_code text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102120000') then
    raise exception 'COMPENSATION_IFACE_DRIFT: ledger row 20261102120000 already exists; this file is already applied. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application where application_id = 5 and application_code = 'WFO' and status = true) then
    raise exception 'COMPENSATION_IFACE_DRIFT: application_id 5 (WFO) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (select 1 from admin.application_module where module_id = 11 and application_id = 5 and status = true) then
    raise exception 'COMPENSATION_IFACE_DRIFT: module_id 11 (People, application 5) is missing or inactive. Nothing was changed.';
  end if;
  select interface_id, module_id, application_id, status into v_parent from admin.application_interface where interface_code = 'WFO_HR_EMPLOYEE';
  if not found or v_parent.interface_id <> 70 or v_parent.module_id <> 11 or v_parent.application_id <> 5 or v_parent.status is not true then
    raise exception 'COMPENSATION_IFACE_DRIFT: parent WFO_HR_EMPLOYEE is not interface 70 in module 11 of application 5 (found %). Nothing was changed.', coalesce(v_parent.interface_id::text, 'none');
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_EMP_COMPENSATION' and module_id = 11 and application_id = 5 and parent_interface_id = 70) then
    raise exception 'COMPENSATION_IFACE_DRIFT: the model row WFO_HR_EMP_COMPENSATION is missing or has moved. Nothing was changed.';
  end if;
  foreach v_code in array array['WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX'] loop
    if exists (select 1 from admin.application_interface where interface_code = v_code) then
      raise exception 'COMPENSATION_IFACE_DRIFT: interface_code % already exists. Nothing was changed.', v_code;
    end if;
  end loop;
  if exists (select 1 from admin.application_interface where route = '/wfo/people/compensation') then
    raise exception 'COMPENSATION_IFACE_DRIFT: route /wfo/people/compensation is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where component_key = 'wfo.people.compensation') then
    raise exception 'COMPENSATION_IFACE_DRIFT: component_key wfo.people.compensation is already used. Nothing was changed.';
  end if;
  if exists (select 1 from admin.application_interface where application_id = 5 and module_id = 11 and parent_interface_id is null and display_order = 15 and status = true) then
    raise exception 'COMPENSATION_IFACE_DRIFT: another People page already has display_order 15. Nothing was changed.';
  end if;
end $preflight$;

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
values
  (5, 11, null, 'WFO_HR_COMPENSATION', 'Compensation',
   'Pay, bank account and tax profile for each person.',
   true, 'PAGE', '/wfo/people/compensation', 'wfo.people.compensation', true, 15),
  (5, 11, 70, 'WFO_HR_EMP_BANK', 'Bank account',
   'Bank account tab of People > Compensation. A privilege gate only; no route.',
   true, 'TAB', null, null, false, 41),
  (5, 11, 70, 'WFO_HR_EMP_TAX', 'Tax profile',
   'Tax profile tab of People > Compensation. A privilege gate only; no route.',
   true, 'TAB', null, null, false, 42);

do $postcheck$
begin
  if (select count(*) from admin.application_interface where interface_code in ('WFO_HR_COMPENSATION', 'WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX') and status = true and application_id = 5 and module_id = 11) <> 3 then
    raise exception 'COMPENSATION_IFACE_DRIFT: postcheck failed, the three rows are not all active under module 11. Rolling back.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_HR_COMPENSATION' and interface_type = 'PAGE' and route = '/wfo/people/compensation'
                   and component_key = 'wfo.people.compensation' and is_navigable and parent_interface_id is null and display_order = 15) then
    raise exception 'COMPENSATION_IFACE_DRIFT: postcheck failed, the page row is not as specified. Rolling back.';
  end if;
  if (select count(*) from admin.application_interface where interface_code in ('WFO_HR_EMP_BANK', 'WFO_HR_EMP_TAX') and interface_type = 'TAB' and parent_interface_id = 70
        and route is null and component_key is null and not is_navigable) <> 2 then
    raise exception 'COMPENSATION_IFACE_DRIFT: postcheck failed, the tab rows are not as specified. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102120000', 'payroll_compensation_interfaces');

commit;

-- PROPOSED -- NOT APPLIED. Payroll build, file 12: register the Monthly Payroll screen and put the
-- Payroll module after Documents in the MFIN menu. Rewrite of the earlier Stage 1 draft.
--
--   * Registers ONE interface: MFIN_MONTHLY_PAYROLL (/mfin/payroll/monthly, component_key
--     mfin.payroll.monthly), application MFIN, module MFIN_PAYROLL (module_id 26).
--     The component key already resolves in src/features/mfin/mfin-component-registry.ts to
--     AdminMonthlyPayrollPage, and mfin-navigation-registration.test.ts asserts the route and key
--     against the migration copy of this file.
--   * Sets admin.application_module.display_order of module 26 to 65: after Documents (60), before
--     Administration (70). It is 99 today.
--   * WFO_MY_PAYSLIPS is already live and is NOT registered here. MFIN_STATUTORY_LIABILITIES is
--     dropped: that screen does not exist yet.
--
-- This file does not touch admin.role_interface_privilege. Grants are in 17_payroll_roles_REVIEW.sql.
-- Lives outside supabase/migrations/ until the owner says 'applied'; an identical copy then sits at
-- supabase/migrations/20261020110000_payroll_stage1_interface_registration.sql.
-- Records itself in supabase_migrations.schema_migrations as 20261020110000.

begin;

do $preflight$
declare
  v_docs_order integer;
begin
  if not exists (select 1 from admin.application where application_id = 4 and application_code = 'MFIN' and status = true) then
    raise exception 'PAYROLL_STAGE1_DRIFT: application_id 4 (MFIN) is missing or inactive. Nothing was changed.';
  end if;
  if not exists (
    select 1 from admin.application_module
    where module_id = 26 and application_id = 4 and module_code = 'MFIN_PAYROLL' and status = true
  ) then
    raise exception 'PAYROLL_STAGE1_DRIFT: module_id 26 (MFIN_PAYROLL, application 4) is not in the expected state. Nothing was changed.';
  end if;

  select display_order into v_docs_order from admin.application_module where module_id = 7 and application_id = 4;
  if v_docs_order is distinct from 60 then
    raise exception 'PAYROLL_STAGE1_DRIFT: Documents (module_id 7) display_order is %, expected 60. Nothing was changed.', v_docs_order;
  end if;
  if exists (
    select 1 from admin.application_module
    where application_id = 4 and status = true and module_id <> 26 and display_order > 60 and display_order < 70
  ) then
    raise exception 'PAYROLL_STAGE1_DRIFT: another MFIN module already sits between display_order 60 and 70. Nothing was changed.';
  end if;

  if exists (select 1 from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL') then
    raise exception 'PAYROLL_STAGE1_DRIFT: MFIN_MONTHLY_PAYROLL already exists. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261020110000') then
    raise exception 'PAYROLL_STAGE1_DRIFT: ledger row 20261020110000 already exists. Nothing was changed.';
  end if;
end $preflight$;

update admin.application_module set display_order = 65 where module_id = 26 and application_id = 4;

insert into admin.application_interface
  (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description,
   status, interface_type, route, component_key, is_navigable, display_order)
values
  (4, 26, null, 'MFIN_MONTHLY_PAYROLL', 'Monthly Payroll',
   'Generate payroll, review and edit payslips, approve and publish them.',
   true, 'PAGE', '/mfin/payroll/monthly', 'mfin.payroll.monthly', true, 10);

do $postcheck$
begin
  if (select count(*) from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL' and status = true and module_id = 26) <> 1 then
    raise exception 'PAYROLL_STAGE1_DRIFT: postcheck failed, MFIN_MONTHLY_PAYROLL is not active under module 26.';
  end if;
  if (select display_order from admin.application_module where module_id = 26) <> 65 then
    raise exception 'PAYROLL_STAGE1_DRIFT: postcheck failed, module 26 display_order is not 65.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name)
values ('20261020110000', 'payroll_stage1_interface_registration');

commit;

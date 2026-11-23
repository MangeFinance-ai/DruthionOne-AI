-- PROPOSED ROLLBACK for 15_dts_pvt_payroll_seed_PROPOSED.sql -- NOT RUN.
-- Removes exactly the rows that file wrote (identified by the 'seed:15_dts_pvt_payroll_seed'
-- marker in description / change_reason) and its ledger row. Rows added by anyone else are kept.
-- Refuses to run once organization 181 has payroll runs or payslips, because payslip lines
-- reference component rows.

begin;

do $guard$
begin
  if exists (select 1 from wfo.wfo_payroll_run where organization_id = 181)
     or exists (select 1 from wfo.wfo_payslip where organization_id = 181) then
    raise exception 'DTS_PVT_PAYROLL_SEED_ROLLBACK_BLOCKED: organization 181 has payroll runs or payslips; remove them deliberately first.';
  end if;
end
$guard$;

delete from wfo.wfo_employee_compensation
where organization_id = 181 and starts_with(change_reason, 'seed:15_dts_pvt_payroll_seed');

delete from wfo.wfo_payroll_component_config
where organization_id = 181 and starts_with(description, 'seed:15_dts_pvt_payroll_seed');

do $postcheck$
begin
  if exists (select 1 from wfo.wfo_employee_compensation
             where organization_id = 181 and starts_with(change_reason, 'seed:15_dts_pvt_payroll_seed'))
     or exists (select 1 from wfo.wfo_payroll_component_config
                where organization_id = 181 and starts_with(description, 'seed:15_dts_pvt_payroll_seed')) then
    raise exception 'Rollback postcondition failed: seeded rows remain.';
  end if;
end
$postcheck$;

delete from supabase_migrations.schema_migrations where version = '20261030150000';

notify pgrst, 'reload schema';

commit;

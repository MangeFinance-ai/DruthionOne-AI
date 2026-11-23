-- Rollback for 13_payroll_stage2_functions_PROPOSED.sql: drops the 12 granted functions and the 3 internal helpers.
-- Payslips and runs already generated are left in place.
begin;

drop function if exists wfo.fn_wfo_generate_payroll_run(bigint, date);
drop function if exists wfo.fn_wfo_cancel_payroll_run(uuid);
drop function if exists wfo.fn_wfo_payroll_runs(bigint);
drop function if exists wfo.fn_wfo_payroll_run_detail(uuid);
drop function if exists wfo.fn_wfo_payslip_detail(uuid);
drop function if exists wfo.fn_wfo_set_payslip_line(text, uuid, numeric);
drop function if exists wfo.fn_wfo_add_payslip_line(uuid, text, text, text, numeric);
drop function if exists wfo.fn_wfo_remove_payslip_line(text, uuid);
drop function if exists wfo.fn_wfo_approve_payslip(uuid);
drop function if exists wfo.fn_wfo_publish_payslip(uuid);
drop function if exists wfo.fn_wfo_approve_payroll_run(uuid);
drop function if exists wfo.fn_wfo_publish_payroll_run(uuid);
drop function if exists wfo.fn_payslip_publish_core(uuid);
drop function if exists wfo.fn_payroll_run_roll_status(uuid);
drop function if exists wfo.fn_payslip_recalc(uuid);
delete from supabase_migrations.schema_migrations where version = '20261020120000';

notify pgrst, 'reload schema';

commit;

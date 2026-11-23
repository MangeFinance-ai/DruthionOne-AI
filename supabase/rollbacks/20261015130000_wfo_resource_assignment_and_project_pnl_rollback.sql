-- Rollback for 20261014130000_wfo_resource_assignment_and_project_pnl.sql
-- NOT APPLIED to any database.

begin;

drop view if exists mfin.v_project_pnl;
drop trigger if exists trg_wfo_guard_employee_allocation on wfo.wfo_employee_project;
drop function if exists wfo.fn_wfo_guard_employee_allocation();
alter table wfo.wfo_employee_project drop column if exists allocation_override;
alter table wfo.wfo_employee_project drop column if exists bill_rate;
alter table wfo.wfo_employee_project drop column if exists cost_rate;

commit;

notify pgrst, 'reload schema';

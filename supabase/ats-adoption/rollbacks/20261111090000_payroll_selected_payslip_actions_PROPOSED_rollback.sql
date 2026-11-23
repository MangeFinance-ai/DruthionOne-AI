-- supabase/ats-adoption/rollbacks/20261111090000_payroll_selected_payslip_actions_PROPOSED_rollback.sql
-- Removes the two selected-payslip functions, their internal check helper and the ledger row. No data changes: payslips
-- approved or published through them stay as they are (the same states Approve All and Publish All produce).
-- Deploy an app build without the row checkboxes first, or ticked-row actions will report a missing function.

begin;

do $pre$
begin
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261111090000') then
    raise exception 'PAYROLL_SELECTED_ACTIONS_ROLLBACK_DRIFT: ledger row 20261111090000 is absent; the file was never applied. Nothing was changed.';
  end if;
end
$pre$;

drop function if exists wfo.fn_wfo_approve_payslips(uuid, uuid[]);
drop function if exists wfo.fn_wfo_publish_payslips(uuid, uuid[]);
drop function if exists wfo.fn_payroll_selected_payslips_check(uuid, uuid[], text);
delete from supabase_migrations.schema_migrations where version = '20261111090000';

do $post$
begin
  if to_regprocedure('wfo.fn_wfo_approve_payslips(uuid, uuid[])') is not null or to_regprocedure('wfo.fn_wfo_publish_payslips(uuid, uuid[])') is not null
     or to_regprocedure('wfo.fn_payroll_selected_payslips_check(uuid, uuid[], text)') is not null then
    raise exception 'PAYROLL_SELECTED_ACTIONS_ROLLBACK_DRIFT: a function is still present. Rolling back.';
  end if;
end
$post$;

notify pgrst, 'reload schema';

commit;

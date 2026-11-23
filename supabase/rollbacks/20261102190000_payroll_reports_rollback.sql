-- Rollback for file 37: drops the report functions, restores the two-value download-log check and removes the ledger row.
-- REFUSES while any 'bank_sheet' audit row exists: those rows are the record of who downloaded full account numbers, and deleting them silently would erase it.
-- Archive them deliberately (copy them out), delete them yourself, then run this.
begin;
do $guard$
begin
  if exists (select 1 from wfo.wfo_payroll_download_log where kind = 'bank_sheet') then
    raise exception 'PAYROLL_REPORTS_ROLLBACK_BLOCKED: wfo_payroll_download_log holds bank_sheet audit rows. Archive and delete them deliberately first.';
  end if;
end $guard$;
drop function if exists wfo.fn_payroll_report_runs(bigint);
drop function if exists wfo.fn_payroll_report_variance(uuid, numeric);
drop function if exists wfo.fn_payroll_report_payslip_status(uuid);
drop function if exists wfo.fn_payroll_report_run_audit(uuid);
drop function if exists wfo.fn_payroll_bank_sheet(uuid);
drop function if exists wfo.fn_payroll_report_pay_history(uuid);
drop function if exists wfo.fn_payroll_report_deduction_summary(uuid);
drop function if exists wfo.fn_payroll_report_department_cost(uuid);
alter table wfo.wfo_payroll_download_log drop constraint wfo_payroll_download_log_kind_check;
alter table wfo.wfo_payroll_download_log add constraint wfo_payroll_download_log_kind_check check (kind in ('payslip_pdf', 'register_csv'));
do $postcheck$
begin
  if (select pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'wfo.wfo_payroll_download_log'::regclass and c.conname = 'wfo_payroll_download_log_kind_check')
       <> 'CHECK ((kind = ANY (ARRAY[''payslip_pdf''::text, ''register_csv''::text])))' then
    raise exception 'PAYROLL_REPORTS_ROLLBACK_POSTCHECK: the two-value check was not restored exactly.';
  end if;
end $postcheck$;
delete from supabase_migrations.schema_migrations where version = '20261102190000';
notify pgrst, 'reload schema';
commit;

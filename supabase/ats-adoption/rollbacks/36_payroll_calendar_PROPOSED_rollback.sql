-- Rollback for file 36: drops the calendar functions and table and the ledger row. Run file 39's rollback FIRST (it removes the cascade line that names the table).
-- Refuses while a saved calendar exists: that is a setting someone chose, so delete it deliberately first.
begin;
do $guard$
begin
  if position('wfo_payroll_calendar' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0 then
    raise exception 'PAYROLL_CALENDAR_ROLLBACK_BLOCKED: file 39 is still applied (the organization cascade names the table). Roll file 39 back first.';
  end if;
  if exists (select 1 from wfo.wfo_payroll_calendar) then
    raise exception 'PAYROLL_CALENDAR_ROLLBACK_BLOCKED: wfo_payroll_calendar still holds a saved calendar. Note it down and delete the row deliberately first.';
  end if;
end $guard$;
drop function if exists wfo.fn_payroll_setup_summary(bigint);
drop function if exists wfo.fn_wfo_payroll_calendar_periods(bigint, date, integer);
drop function if exists wfo.fn_wfo_save_payroll_calendar(bigint, jsonb);
drop table if exists wfo.wfo_payroll_calendar;
delete from supabase_migrations.schema_migrations where version = '20261102180000';
notify pgrst, 'reload schema';
commit;

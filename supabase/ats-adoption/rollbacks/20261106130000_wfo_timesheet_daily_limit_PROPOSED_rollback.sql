-- Rollback of 20261106130000.
begin;
drop trigger if exists trg_wfo_timesheet_daily_limit on wfo.wfo_timesheet_entry;
drop function if exists wfo.fn_wfo_timesheet_daily_limit();
notify pgrst, 'reload schema';
commit;

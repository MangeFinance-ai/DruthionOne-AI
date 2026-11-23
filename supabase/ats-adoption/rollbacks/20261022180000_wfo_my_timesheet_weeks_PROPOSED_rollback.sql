-- Rollback for 20261022180000_wfo_my_timesheet_weeks_PROPOSED.sql. Drops the read function only; it owns no data.
-- The History tab falls back to reading each week through fn_my_timesheet.
begin;
do $preflight$
begin
  if to_regprocedure('wfo.fn_my_timesheet_weeks(date,date)') is null then
    raise exception 'WFO_MY_TS_WEEKS_ROLLBACK_DRIFT: wfo.fn_my_timesheet_weeks(date,date) does not exist; nothing to roll back';
  end if;
end $preflight$;

drop function wfo.fn_my_timesheet_weeks(date,date);

do $postcheck$
begin
  if to_regprocedure('wfo.fn_my_timesheet_weeks(date,date)') is not null then
    raise exception 'WFO_MY_TS_WEEKS_ROLLBACK_POSTCHECK: function still exists';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;

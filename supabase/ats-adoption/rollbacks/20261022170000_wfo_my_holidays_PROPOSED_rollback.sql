-- Rollback for 20261022170000_wfo_my_holidays_PROPOSED.sql. Drops the read function only; it owns no data.
-- The Holidays tab, "Upcoming holidays" and the timesheet's holiday rows go back to "not set up yet".
begin;
do $preflight$
begin
  if to_regprocedure('wfo.fn_my_holidays(integer,uuid)') is null then
    raise exception 'WFO_MY_HOLIDAYS_ROLLBACK_DRIFT: wfo.fn_my_holidays(integer,uuid) does not exist; nothing to roll back';
  end if;
end $preflight$;

drop function wfo.fn_my_holidays(integer,uuid);

do $postcheck$
begin
  if to_regprocedure('wfo.fn_my_holidays(integer,uuid)') is not null then
    raise exception 'WFO_MY_HOLIDAYS_ROLLBACK_POSTCHECK: function still exists';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;

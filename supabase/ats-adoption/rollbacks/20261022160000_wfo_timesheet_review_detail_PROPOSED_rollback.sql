-- Rollback for 20261022160000_wfo_timesheet_review_detail_PROPOSED.sql.
-- Drops the read function only; it owns no data. The review drawer then shows its
-- "Entries could not be loaded" banner and keeps Approve / Reject disabled.
begin;
do $preflight$
begin
  if to_regprocedure('wfo.fn_timesheet_review_detail(uuid)') is null then
    raise exception 'WFO_TS_REVIEW_DETAIL_ROLLBACK_DRIFT: wfo.fn_timesheet_review_detail(uuid) does not exist; nothing to roll back';
  end if;
end $preflight$;

drop function wfo.fn_timesheet_review_detail(uuid);

do $postcheck$
begin
  if to_regprocedure('wfo.fn_timesheet_review_detail(uuid)') is not null then
    raise exception 'WFO_TS_REVIEW_DETAIL_ROLLBACK_POSTCHECK: function still exists';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
commit;

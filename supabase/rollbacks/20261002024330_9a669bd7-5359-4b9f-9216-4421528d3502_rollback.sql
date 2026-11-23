-- Rollback for 20261002024330 (adopted from the live ledger; NOT RUN).
-- Drops the three read functions that migration introduced. None existed before it (first appear
-- in commit cbc5451) and no frontend code calls them. Run rollbacks in reverse order:
-- 024330 -> 024139 -> (ats-adoption 01 rollback, if 01 was applied) -> 022033.
begin;
do $guard$
begin
  if exists (select 1 from wfo.wfo_ats_opening) or exists (select 1 from wfo.wfo_ats_candidate)
     or exists (select 1 from wfo.wfo_ats_application) or exists (select 1 from wfo.wfo_ats_stage_history)
     or exists (select 1 from wfo.wfo_ats_interview) or exists (select 1 from wfo.wfo_ats_scorecard)
     or exists (select 1 from wfo.wfo_ats_offer) then
    raise exception 'wfo_ats_* rows exist. This rollback never discards recruiting data. Nothing was changed.';
  end if;
end $guard$;

drop function if exists wfo.fn_wfo_dashboard_summary();
drop function if exists wfo.fn_wfo_org_chart();
drop function if exists wfo.fn_wfo_team_leave_calendar(date, date);
commit;

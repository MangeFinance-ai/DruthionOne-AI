-- Rollback for 20261002024139 (adopted from the live ledger; NOT RUN).
-- Removes the six immutable-field triggers and their function. The forward migration's three
-- column-level REVOKE UPDATE statements are not re-granted: authenticated holds table-level UPDATE
-- (20261002022033), so those column revokes never changed effective privilege.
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

drop trigger if exists wfo_ats_opening_immutable on wfo.wfo_ats_opening;
drop trigger if exists wfo_ats_candidate_immutable on wfo.wfo_ats_candidate;
drop trigger if exists wfo_ats_application_immutable on wfo.wfo_ats_application;
drop trigger if exists wfo_ats_interview_immutable on wfo.wfo_ats_interview;
drop trigger if exists wfo_ats_scorecard_immutable on wfo.wfo_ats_scorecard;
drop trigger if exists wfo_ats_offer_immutable on wfo.wfo_ats_offer;
drop function if exists wfo.fn_ats_guard_immutable_fields();
commit;

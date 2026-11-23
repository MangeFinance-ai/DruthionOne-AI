-- Rollback for 20261002022033 (adopted from the live ledger; NOT RUN).
-- Drops the seven wfo_ats_* tables (children first; their policies, triggers and indexes go with
-- them) and the five functions this migration created. Refuses while any wfo_ats_* row exists, and
-- refuses while organization deletion still references the tables (roll back ats-adoption 01 first).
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

do $order$
begin
  if position('wfo_ats' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0 then
    raise exception 'Organization deletion still references wfo_ats_* -- run ats-adoption/rollbacks/01 first. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_ats_guard_immutable_fields()') is not null then
    raise exception 'Roll back 20261002024139 first. Nothing was changed.';
  end if;
end $order$;
drop table if exists wfo.wfo_ats_scorecard;
drop table if exists wfo.wfo_ats_interview;
drop table if exists wfo.wfo_ats_offer;
drop table if exists wfo.wfo_ats_stage_history;
drop table if exists wfo.wfo_ats_application;
drop table if exists wfo.wfo_ats_candidate;
drop table if exists wfo.wfo_ats_opening;
drop function if exists wfo.fn_ats_decide_offer(uuid, text, text);
drop function if exists wfo.fn_ats_record_stage_change();
drop function if exists wfo.fn_ats_enforce_organization();
drop function if exists wfo.fn_ats_validate_record();
drop function if exists wfo.fn_ats_stamp_updated_at();
commit;

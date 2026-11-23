begin;

create or replace function wfo.fn_ats_guard_immutable_fields()
returns trigger
language plpgsql
set search_path = pg_catalog
as $$
begin
  if new.organization_id is distinct from old.organization_id then
    raise exception using errcode='42501', message='Organization ownership cannot be changed.';
  end if;
  if new.created_by is distinct from old.created_by or new.created_at is distinct from old.created_at then
    raise exception using errcode='42501', message='Record provenance cannot be changed.';
  end if;
  new.updated_by := auth.uid();
  if tg_table_name in ('wfo_ats_opening','wfo_ats_offer') and (
    new.approved_at is distinct from old.approved_at or
    new.approved_by is distinct from old.approved_by or
    new.decision_note is distinct from old.decision_note or
    (tg_table_name='wfo_ats_offer' and new.status in ('APPROVED','REJECTED') and new.status is distinct from old.status)
  ) then
    raise exception using errcode='42501', message='Approval fields can only be changed through the protected decision action.';
  end if;
  return new;
end;
$$;

create trigger wfo_ats_opening_immutable before update on wfo.wfo_ats_opening for each row execute function wfo.fn_ats_guard_immutable_fields();
create trigger wfo_ats_candidate_immutable before update on wfo.wfo_ats_candidate for each row execute function wfo.fn_ats_guard_immutable_fields();
create trigger wfo_ats_application_immutable before update on wfo.wfo_ats_application for each row execute function wfo.fn_ats_guard_immutable_fields();
create trigger wfo_ats_interview_immutable before update on wfo.wfo_ats_interview for each row execute function wfo.fn_ats_guard_immutable_fields();
create trigger wfo_ats_scorecard_immutable before update on wfo.wfo_ats_scorecard for each row execute function wfo.fn_ats_guard_immutable_fields();
create trigger wfo_ats_offer_immutable before update on wfo.wfo_ats_offer for each row execute function wfo.fn_ats_guard_immutable_fields();

revoke update (status, approved_at, approved_by, decision_note, organization_id, created_by, created_at) on wfo.wfo_ats_offer from authenticated;
revoke update (approved_at, approved_by, decision_note, organization_id, created_by, created_at) on wfo.wfo_ats_opening from authenticated;
revoke update (organization_id, created_by, created_at) on wfo.wfo_ats_candidate, wfo.wfo_ats_application, wfo.wfo_ats_interview, wfo.wfo_ats_scorecard from authenticated;

commit;
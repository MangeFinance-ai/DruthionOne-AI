-- Rollback of 20261103220000: drops the transition and insert guard, restores the 20261002024139 guard body.
begin;
drop function if exists wfo.fn_ats_offer_transition(uuid, text, text);
drop trigger if exists wfo_ats_offer_insert_guard on wfo.wfo_ats_offer;
drop function if exists wfo.fn_ats_offer_insert_guard();
create or replace function wfo.fn_ats_guard_immutable_fields()
returns trigger language plpgsql set search_path = pg_catalog as $$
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
revoke execute on function wfo.fn_ats_guard_immutable_fields() from public, anon, authenticated;
notify pgrst, 'reload schema';
commit;

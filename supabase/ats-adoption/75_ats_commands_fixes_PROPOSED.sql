-- Druthion ATS command fixes (schema `ats`). Follows 74_ats_commands_gaps_PROPOSED.sql (never edited; the four
-- functions are redefined here with create or replace, which keeps owner postgres and the existing ACLs).
-- Same pattern: security definer, set search_path = ats, pg_temp, EXECUTE to authenticated only.
-- 1 scorecard trigger now also refuses DELETE of a submitted scorecard.
-- 2 fn_complete_interview requires candidate_application.status = 'ACTIVE' (55000).
-- 3 fn_create_offer refuses when the application already has an ACCEPTED offer (55000, ATS_OFFER_ALREADY_ACCEPTED).
--   It also refuses when the application already has a live offer (DRAFT, PENDING_APPROVAL, APPROVED, SENT):
--   one live offer per application (55000, ATS_OFFER_LIVE_EXISTS). The ACCEPTED check runs first and keeps priority.
-- 4 fn_decide_offer: closed transition map (below); APPROVED refused when offer.created_by is NULL
--   (55000, ATS_OFFER_CREATOR_UNKNOWN) instead of approving it.
-- Wrapped in begin/commit (docs/DATABASE.md §2 rule 4); everything here is transactional DDL.

begin;

-- 1 scorecard immutability (UPDATE and DELETE) --------------------------------------------------
create or replace function ats.tg_scorecard_immutable_after_submit()
returns trigger language plpgsql set search_path = ats, pg_temp as $$
begin
  if old.submitted_at is not null then
    raise exception 'A submitted scorecard cannot be changed or deleted.' using errcode = '55000', hint = 'ATS_SCORECARD_SUBMITTED';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end $$;
drop trigger if exists interview_scorecard_immutable_after_submit on ats.interview_scorecard;
create trigger interview_scorecard_immutable_after_submit before update or delete on ats.interview_scorecard
  for each row execute function ats.tg_scorecard_immutable_after_submit();

-- 2 fn_complete_interview -----------------------------------------------------------------------
-- Map (interview_status_check REQUESTED,SCHEDULED,COMPLETED,FEEDBACK_DUE,RESCHEDULED,CANCELLED,NO_SHOW), unchanged:
--   SCHEDULED|RESCHEDULED -> COMPLETED|FEEDBACK_DUE|NO_SHOW;  FEEDBACK_DUE -> COMPLETED.  Nothing else.
-- New: the application must be ACTIVE (candidate_application_status_check ACTIVE,ON_HOLD,REJECTED,WITHDRAWN).
create or replace function ats.fn_complete_interview(p_interview_id uuid, p_expected_revision integer, p_to_status text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app_id uuid;
  v_app ats.candidate_application%rowtype;
  v_iv ats.interview%rowtype;
  v_from text;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_INTERVIEW'], 'UPDATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  -- Lock order application -> interview: unlocked read of the parent id, lock parent, lock child with re-check.
  select i.application_id into v_app_id from ats.interview i where i.organization_id = v_org and i.id = p_interview_id;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;
  select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;
  select * into v_iv from ats.interview
   where organization_id = v_org and id = p_interview_id and application_id = v_app_id for update;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;

  if p_expected_revision is distinct from v_iv.revision then
    raise exception 'Interview was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_app.status <> 'ACTIVE' then
    raise exception 'Application must be active.' using errcode = '55000';
  end if;
  if p_to_status is null or p_to_status not in ('REQUESTED','SCHEDULED','COMPLETED','FEEDBACK_DUE','RESCHEDULED','CANCELLED','NO_SHOW') then
    raise exception 'Unknown interview status.' using errcode = '23514';
  end if;
  if not ((v_iv.status in ('SCHEDULED','RESCHEDULED') and p_to_status in ('COMPLETED','FEEDBACK_DUE','NO_SHOW'))
          or (v_iv.status = 'FEEDBACK_DUE' and p_to_status = 'COMPLETED')) then
    raise exception 'Interview status move not allowed.' using errcode = '55000';
  end if;

  v_from := v_iv.status;
  update ats.interview set status = p_to_status, revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_iv.id
  returning * into v_iv;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW', v_iv.id, 'INTERVIEW_COMPLETED', v_uid, v_corr,
          jsonb_build_object('interview_id', v_iv.id, 'application_id', v_app_id, 'from_status', v_from, 'to_status', p_to_status));

  return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 3 fn_create_offer -----------------------------------------------------------------------------
-- New: refused while another offer for the application is ACCEPTED. The application row lock (also taken by
-- fn_decide_offer before it can accept) serializes this check against a concurrent acceptance.
create or replace function ats.fn_create_offer(p_application_id uuid, p_expected_revision integer, p_engagement_type text,
  p_pay_rate numeric, p_bill_rate numeric, p_rate_unit text, p_currency_code text, p_start_date date, p_end_date date)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app ats.candidate_application%rowtype;
  v_offer ats.offer%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_OFFER'], 'CREATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_app.revision then
    raise exception 'Application was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_app.status <> 'ACTIVE' or v_app.current_stage <> 'OFFER' then
    raise exception 'Application must be active and at stage OFFER.' using errcode = '55000';
  end if;

  if p_engagement_type is not null and p_engagement_type not in ('W2','C2C','1099','FULL_TIME') then
    raise exception 'Unknown engagement type.' using errcode = '23514';
  end if;
  if p_rate_unit is null or p_rate_unit not in ('HOUR','DAY','MONTH','YEAR') then
    raise exception 'Unknown rate unit.' using errcode = '23514';
  end if;
  if coalesce(p_currency_code, '') !~ '^[A-Z]{3}$' then
    raise exception 'Currency code must be 3 upper-case letters.' using errcode = '23514';
  end if;
  if coalesce(p_pay_rate, 0) < 0 or coalesce(p_bill_rate, 0) < 0 then
    raise exception 'Rates must not be negative.' using errcode = '23514';
  end if;
  if p_start_date is not null and p_end_date is not null and p_start_date > p_end_date then
    raise exception 'Start date must not be after end date.' using errcode = '23514';
  end if;

  -- After input validation, so malformed input still reports 23514 first.
  if exists (select 1 from ats.offer o where o.organization_id = v_org and o.application_id = v_app.id and o.status = 'ACCEPTED') then
    raise exception 'ATS_OFFER_ALREADY_ACCEPTED: this application already has an accepted offer.'
      using errcode = '55000', hint = 'ATS_OFFER_ALREADY_ACCEPTED';
  end if;
  -- One live offer per application. No index needed: the application row lock (FOR UPDATE above) serializes
  -- concurrent creates for the same application.
  if exists (select 1 from ats.offer o where o.organization_id = v_org and o.application_id = v_app.id
              and o.status in ('DRAFT','PENDING_APPROVAL','APPROVED','SENT')) then
    raise exception 'ATS_OFFER_LIVE_EXISTS: withdraw the live offer before creating another.'
      using errcode = '55000', hint = 'ATS_OFFER_LIVE_EXISTS';
  end if;

  insert into ats.offer (organization_id, application_id, version_no, engagement_type, pay_rate, bill_rate, rate_unit,
                         currency_code, start_date, end_date, status, created_by)
  values (v_org, v_app.id,
          (select coalesce(max(o.version_no), 0) + 1 from ats.offer o where o.organization_id = v_org and o.application_id = v_app.id),
          p_engagement_type, p_pay_rate, p_bill_rate, p_rate_unit, p_currency_code, p_start_date, p_end_date, 'DRAFT', v_uid)
  returning * into v_offer;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'OFFER', v_offer.id, 'OFFER_CREATED', v_uid, v_corr,
          jsonb_build_object('offer_id', v_offer.id, 'application_id', v_app.id, 'version_no', v_offer.version_no,
                             'from_status', null, 'to_status', 'DRAFT'));

  return jsonb_build_object('entity', to_jsonb(v_offer), 'revision', v_offer.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 4 fn_decide_offer -----------------------------------------------------------------------------
-- p_decision is the TARGET status. Allowed (all nine offer_status_check values appear):
--   PENDING_APPROVAL -> APPROVED | REJECTED            (ATS_OFFER:APPROVE)
--   PENDING_APPROVAL -> WITHDRAWN                      (ATS_OFFER:UPDATE, like every WITHDRAWN)
--   APPROVED         -> SENT | WITHDRAWN               (ATS_OFFER:UPDATE)
--   SENT             -> ACCEPTED | DECLINED | EXPIRED | WITHDRAWN
--   DRAFT            -> WITHDRAWN
-- 10 allowed of the 81 (from, to) pairs; nothing else (55000). A DRAFT reaches PENDING_APPROVAL only through fn_submit_offer_for_approval.
-- REJECTED, ACCEPTED, DECLINED, WITHDRAWN, EXPIRED are terminal. Unchanged: privileges, separation of duty,
-- ATS_OFFER_ALREADY_ACCEPTED trap, accepted_at + application.offer_accepted_at in one transaction, audit row.
create or replace function ats.fn_decide_offer(p_offer_id uuid, p_expected_revision integer, p_decision text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_offer ats.offer%rowtype;
  v_app ats.candidate_application%rowtype;
  v_ok boolean;
  v_app_id uuid;
  v_from text;
  v_con text;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if p_decision is null or p_decision not in ('DRAFT','PENDING_APPROVAL','APPROVED','REJECTED','SENT','ACCEPTED','DECLINED','WITHDRAWN','EXPIRED') then
    raise exception 'Unknown offer decision.' using errcode = '23514';
  end if;
  if not coalesce(ats.fn_can(array['ATS_OFFER'], case when p_decision in ('APPROVED','REJECTED') then 'APPROVE' else 'UPDATE' end), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  -- Agreed lock order: application, then offer. An unlocked read finds the application id first;
  -- after both locks the offer is re-checked to still belong to that application.
  select o.application_id into v_app_id from ats.offer o where o.organization_id = v_org and o.id = p_offer_id;
  if not found then raise exception 'Offer not found.' using errcode = 'P0002'; end if;
  select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;
  if not found then raise exception 'Offer not found.' using errcode = 'P0002'; end if;
  select * into v_offer from ats.offer
   where organization_id = v_org and id = p_offer_id and application_id = v_app_id for update;
  if not found then raise exception 'Offer not found.' using errcode = 'P0002'; end if;

  if p_expected_revision is distinct from v_offer.revision then
    raise exception 'Offer was changed by someone else; reload and try again.' using errcode = '40001';
  end if;

  v_ok := case p_decision
    when 'APPROVED'  then v_offer.status = 'PENDING_APPROVAL'
    when 'REJECTED'  then v_offer.status = 'PENDING_APPROVAL'
    when 'SENT'      then v_offer.status = 'APPROVED'
    when 'ACCEPTED'  then v_offer.status = 'SENT'
    when 'DECLINED'  then v_offer.status = 'SENT'
    when 'EXPIRED'   then v_offer.status = 'SENT'
    when 'WITHDRAWN' then v_offer.status in ('DRAFT','PENDING_APPROVAL','APPROVED','SENT')
    else false end;
  if not v_ok then raise exception 'Decision not allowed from the current offer status.' using errcode = '55000'; end if;

  -- Fails closed: an offer with no recorded creator cannot be checked for separation of duty, so it is not approvable.
  if p_decision = 'APPROVED' and v_offer.created_by is null then
    raise exception 'ATS_OFFER_CREATOR_UNKNOWN: an offer with no recorded creator cannot be approved.'
      using errcode = '55000', hint = 'ATS_OFFER_CREATOR_UNKNOWN';
  end if;

  if p_decision = 'APPROVED' and v_offer.created_by = v_uid then
    raise exception 'ATS_OFFER_SEPARATION_OF_DUTY: the creator of an offer cannot approve it.'
      using errcode = '42501', hint = 'ATS_OFFER_SEPARATION_OF_DUTY';
  end if;

  if p_decision = 'ACCEPTED' then
    if v_app.status <> 'ACTIVE' or v_app.current_stage <> 'OFFER' then
      raise exception 'Application must be active and at stage OFFER.' using errcode = '55000';
    end if;
    update ats.candidate_application
       set offer_accepted_at = now(), revision = revision + 1, updated_at = now()
     where organization_id = v_org and id = v_app.id;
  end if;

  v_from := v_offer.status;
  begin
    update ats.offer
       set status = p_decision,
           approved_by = case when p_decision = 'APPROVED' then v_uid else approved_by end,
           approved_at = case when p_decision = 'APPROVED' then now() else approved_at end,
           accepted_at = case when p_decision = 'ACCEPTED' then now() else null end,
           revision = revision + 1, updated_at = now()
     where organization_id = v_org and id = v_offer.id
    returning * into v_offer;
  exception when unique_violation then
    get stacked diagnostics v_con = constraint_name;
    if v_con = 'offer_one_accepted_per_application_uidx' then
      raise exception 'ATS_OFFER_ALREADY_ACCEPTED: another offer for this application is already accepted.'
        using errcode = '23505', hint = 'ATS_OFFER_ALREADY_ACCEPTED';
    end if;
    raise;
  end;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'OFFER', v_offer.id, 'OFFER_DECIDED', v_uid, v_corr,
          jsonb_build_object('offer_id', v_offer.id, 'application_id', v_app_id, 'from_status', v_from, 'to_status', p_decision));

  return jsonb_build_object('entity', to_jsonb(v_offer), 'revision', v_offer.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

alter function ats.tg_scorecard_immutable_after_submit() owner to postgres;

commit;

-- Rollback of 74_ats_commands_gaps_PROPOSED.sql. Refuses if ats.audit_event holds any row (audit rows are never deleted).
-- The three replaced function bodies below are copied verbatim from 73_ats_commands_PROPOSED.sql.
begin;
do $$ begin
  if to_regclass('ats.audit_event') is not null and exists (select 1 from ats.audit_event) then
    raise exception 'ats.audit_event is not empty; refusing to roll back (audit rows are never deleted).' using errcode = '55000';
  end if;
end $$;
drop trigger if exists interview_scorecard_immutable_after_submit on ats.interview_scorecard;
drop function if exists ats.tg_scorecard_immutable_after_submit();
drop function if exists ats.fn_complete_interview(uuid,integer,text);
drop function if exists ats.fn_create_offer(uuid,integer,text,numeric,numeric,text,text,date,date);
drop function if exists ats.fn_submit_offer_for_approval(uuid,integer);
drop index if exists ats.vendor_contact_vendor_id_idx;
drop index if exists ats.offer_one_accepted_per_application_uidx;

-- 5 ---------------------------------------------------------------------------------------------
-- response_due_at defaults to sent_at + 2 days. Does NOT reserve vendor quota (open hazard) and does not move stage.
create or replace function ats.fn_send_submission(p_submission_id uuid, p_expected_revision integer, p_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_sub ats.submission%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_SUBMISSION'], 'UPDATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  select * into v_sub from ats.submission where organization_id = v_org and id = p_submission_id for update;
  if not found then raise exception 'Submission not found.' using errcode = 'P0002'; end if;
  if p_idempotency_key is null then raise exception 'Idempotency key is required.' using errcode = '23514'; end if;

  -- Replay: same key returns the original, no second event; checked before the revision guard.
  if v_sub.sent_at is not null then
    if v_sub.idempotency_key = p_idempotency_key then
      select e.correlation_id into v_corr from ats.submission_event e
       where e.organization_id = v_org and e.submission_id = v_sub.id and e.to_status = 'SENT'
       order by e.created_at, e.id limit 1;
      return jsonb_build_object('entity', to_jsonb(v_sub), 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', true);
    end if;
    raise exception 'Submission was already sent.' using errcode = '55000';
  end if;

  if p_expected_revision is distinct from v_sub.revision then
    raise exception 'Submission was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_sub.status <> 'READY' then raise exception 'Only a READY submission can be sent.' using errcode = '55000'; end if;

  -- status and sent_at change in one UPDATE to satisfy CHECK ((status in DRAFT,READY) = (sent_at is null) ...).
  update ats.submission
     set status = 'SENT', sent_at = now(), sent_by = v_uid, idempotency_key = p_idempotency_key,
         response_due_at = now() + interval '2 days', revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_sub.id
  returning * into v_sub;
  insert into ats.submission_event (organization_id, submission_id, from_status, to_status, actor_kind, actor_auth_user_id, correlation_id)
  values (v_org, v_sub.id, 'READY', 'SENT', 'RECRUITER', v_uid, v_corr);

  return jsonb_build_object('entity', to_jsonb(v_sub), 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 9 ---------------------------------------------------------------------------------------------
-- A scorecard is a named human's recommendation with evidence. It never changes application stage or status.
create or replace function ats.fn_submit_scorecard(p_interview_id uuid, p_recommendation text, p_decision_evidence text, p_identity_score numeric, p_depth_score numeric, p_communication_score numeric, p_technical_score numeric)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_iv ats.interview%rowtype;
  v_sc ats.interview_scorecard%rowtype;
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

  select * into v_iv from ats.interview where organization_id = v_org and id = p_interview_id for update;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;

  if btrim(coalesce(p_decision_evidence, '')) = '' then raise exception 'Decision evidence is required.' using errcode = '23514'; end if;
  if p_recommendation is null or p_recommendation not in ('ADVANCE','HOLD','REJECT') then
    raise exception 'Recommendation must be ADVANCE, HOLD or REJECT.' using errcode = '23514';
  end if;
  if not (coalesce(p_identity_score, 0) between 0 and 5 and coalesce(p_depth_score, 0) between 0 and 5
          and coalesce(p_communication_score, 0) between 0 and 5 and coalesce(p_technical_score, 0) between 0 and 5) then
    raise exception 'Scores must be between 0 and 5.' using errcode = '23514';
  end if;

  -- Replay / immutability on unique (interview, interviewer). Scores compared after the column's numeric(2,1) rounding.
  select * into v_sc from ats.interview_scorecard
   where organization_id = v_org and interview_id = v_iv.id and interviewer_auth_user_id = v_uid;
  if found then
    if v_sc.identity_score is not distinct from p_identity_score::numeric(2,1)
       and v_sc.depth_score is not distinct from p_depth_score::numeric(2,1)
       and v_sc.communication_score is not distinct from p_communication_score::numeric(2,1)
       and v_sc.technical_score is not distinct from p_technical_score::numeric(2,1)
       and v_sc.recommendation = p_recommendation
       and v_sc.decision_evidence = btrim(p_decision_evidence) then
      return jsonb_build_object('entity', to_jsonb(v_sc), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', true);
    end if;
    raise exception 'A submitted scorecard cannot be changed.' using errcode = '55000';
  end if;

  if v_iv.status in ('CANCELLED','NO_SHOW') then
    raise exception 'Interview is cancelled or a no-show.' using errcode = '55000';
  end if;

  insert into ats.interview_scorecard (organization_id, interview_id, interviewer_auth_user_id, identity_score, depth_score,
                                       communication_score, technical_score, recommendation, decision_evidence, submitted_at)
  values (v_org, v_iv.id, v_uid, p_identity_score, p_depth_score, p_communication_score, p_technical_score,
          p_recommendation, btrim(p_decision_evidence), now())
  returning * into v_sc;

  return jsonb_build_object('entity', to_jsonb(v_sc), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 10 --------------------------------------------------------------------------------------------
-- p_decision is the TARGET offer.status. Legal: DRAFT/PENDING_APPROVAL -> APPROVED|REJECTED (ATS_OFFER:APPROVE);
-- APPROVED -> SENT; SENT -> ACCEPTED|DECLINED; DRAFT/PENDING_APPROVAL/APPROVED/SENT -> WITHDRAWN (ATS_OFFER:UPDATE).
-- DRAFT, PENDING_APPROVAL and EXPIRED are valid statuses but not reachable here (55000).
-- accepted_at is set in the same UPDATE as ACCEPTED and nulled otherwise (CHECK (status='ACCEPTED') = (accepted_at is not null)).
-- Never creates an employee and never sets handoff columns.
create or replace function ats.fn_decide_offer(p_offer_id uuid, p_expected_revision integer, p_decision text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_offer ats.offer%rowtype;
  v_app ats.candidate_application%rowtype;
  v_ok boolean;
  v_app_id uuid;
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
    when 'APPROVED'  then v_offer.status in ('DRAFT','PENDING_APPROVAL')
    when 'REJECTED'  then v_offer.status in ('DRAFT','PENDING_APPROVAL')
    when 'SENT'      then v_offer.status = 'APPROVED'
    when 'ACCEPTED'  then v_offer.status = 'SENT'
    when 'DECLINED'  then v_offer.status = 'SENT'
    when 'WITHDRAWN' then v_offer.status in ('DRAFT','PENDING_APPROVAL','APPROVED','SENT')
    else false end;
  if not v_ok then raise exception 'Decision not allowed from the current offer status.' using errcode = '55000'; end if;

  if p_decision = 'ACCEPTED' then
    if v_app.status <> 'ACTIVE' or v_app.current_stage <> 'OFFER' then
      raise exception 'Application must be active and at stage OFFER.' using errcode = '55000';
    end if;
    update ats.candidate_application
       set offer_accepted_at = now(), revision = revision + 1, updated_at = now()
     where organization_id = v_org and id = v_app.id;
  end if;

  update ats.offer
     set status = p_decision,
         approved_by = case when p_decision = 'APPROVED' then v_uid else approved_by end,
         approved_at = case when p_decision = 'APPROVED' then now() else approved_at end,
         accepted_at = case when p_decision = 'ACCEPTED' then now() else null end,
         revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_offer.id
  returning * into v_offer;

  return jsonb_build_object('entity', to_jsonb(v_offer), 'revision', v_offer.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- Functions above now reference no audit_event, so it can go.
drop table if exists ats.audit_event;
grant execute on function ats.fn_reserve_vendor_quota(uuid,uuid,integer) to authenticated;
commit;

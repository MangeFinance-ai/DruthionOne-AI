-- Druthion ATS command gaps (schema `ats`). Follows 73_ats_commands_PROPOSED.sql (never edited; replaced
-- functions are redefined here with create or replace). Same pattern: security definer,
-- set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
-- Adds: vendor_contact(vendor_id) index; one-ACCEPTED-offer-per-application index (named error in fn_decide_offer);
-- fn_complete_interview; fn_create_offer; fn_submit_offer_for_approval; approval separation of duty;
-- quota consumption inside fn_send_submission (fn_reserve_vendor_quota becomes internal: no authenticated EXECUTE);
-- ats.audit_event + six writers; scorecard rows immutable once submitted (trigger).
-- Scorecards still never move stage or status. No panel-membership check (owner decision pending).

-- 1 indexes -------------------------------------------------------------------------------------
-- vendor_contact_vendor_idx is (organization_id, vendor_id); the FK to mfin.vendor is on vendor_id alone.
create index vendor_contact_vendor_id_idx on ats.vendor_contact (vendor_id);
create unique index offer_one_accepted_per_application_uidx on ats.offer (organization_id, application_id) where status = 'ACCEPTED';

-- 2 audit_event ---------------------------------------------------------------------------------
-- detail carries ids and status transitions only: never rates, scores, evidence text or names.
create table ats.audit_event (
  id bigint generated always as identity primary key,
  organization_id bigint not null references admin.organization(organization_id),
  entity_type text not null check (entity_type in ('OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA')),
  entity_id uuid not null,
  action text not null check (action in ('OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED',
                                         'INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED')),
  actor_auth_user_id uuid not null,
  correlation_id uuid not null,
  detail jsonb not null default '{}',
  created_at timestamptz not null default now()
);
-- Leads with organization_id, so it also serves the organization_id FK.
create index audit_event_entity_idx on ats.audit_event (organization_id, entity_type, entity_id);

alter table ats.audit_event enable row level security;
alter table ats.audit_event force row level security;
create policy active_organization_only on ats.audit_event as restrictive for all to authenticated
  using (organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id = (select admin.fn_caller_organization_id()));
create policy must_change_password_guard on ats.audit_event as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true)
  with check ((select admin.fn_session_must_change_password()) is not true);
create policy audit_event_read on ats.audit_event as permissive for select to authenticated
  using ((select ats.fn_can('{ATS_REPORT}'::text[], 'READ')));
revoke all on ats.audit_event from public, anon, authenticated;
grant select on ats.audit_event to authenticated;
grant all on ats.audit_event to service_role;

-- 3 scorecard immutability ----------------------------------------------------------------------
create or replace function ats.tg_scorecard_immutable_after_submit()
returns trigger language plpgsql set search_path = ats, pg_temp as $$
begin
  if old.submitted_at is not null then
    raise exception 'A submitted scorecard cannot be changed.' using errcode = '55000', hint = 'ATS_SCORECARD_SUBMITTED';
  end if;
  return new;
end $$;
revoke all on function ats.tg_scorecard_immutable_after_submit() from public, anon, authenticated;
create trigger interview_scorecard_immutable_after_submit before update on ats.interview_scorecard
  for each row execute function ats.tg_scorecard_immutable_after_submit();

-- 4 fn_complete_interview -----------------------------------------------------------------------
-- Map (from interview_status_check REQUESTED,SCHEDULED,COMPLETED,FEEDBACK_DUE,RESCHEDULED,CANCELLED,NO_SHOW):
--   SCHEDULED|RESCHEDULED -> COMPLETED|FEEDBACK_DUE|NO_SHOW;  FEEDBACK_DUE -> COMPLETED.  Nothing else.
-- COMPLETED and FEEDBACK_DUE are the statuses fn_transition_stage's OFFER gate accepts.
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

-- 5 fn_create_offer -----------------------------------------------------------------------------
-- DRAFT, version_no = max+1 per (organization_id, application_id); the application row lock serializes it.
-- p_expected_revision is the APPLICATION revision (the application is not modified). Not idempotent: each call is a new version.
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

-- 6 fn_submit_offer_for_approval ----------------------------------------------------------------
create or replace function ats.fn_submit_offer_for_approval(p_offer_id uuid, p_expected_revision integer)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app_id uuid;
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
  if not coalesce(ats.fn_can(array['ATS_OFFER'], 'UPDATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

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
  if v_offer.status <> 'DRAFT' then raise exception 'Only a DRAFT offer can be submitted for approval.' using errcode = '55000'; end if;

  update ats.offer set status = 'PENDING_APPROVAL', revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_offer.id
  returning * into v_offer;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'OFFER', v_offer.id, 'OFFER_SUBMITTED_FOR_APPROVAL', v_uid, v_corr,
          jsonb_build_object('offer_id', v_offer.id, 'application_id', v_app_id, 'from_status', 'DRAFT', 'to_status', 'PENDING_APPROVAL'));

  return jsonb_build_object('entity', to_jsonb(v_offer), 'revision', v_offer.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 7 fn_send_submission (replaced) ---------------------------------------------------------------
-- Now consumes vendor quota in the same transaction. ats.submission has no opening_id: it is read from
-- candidate_application via submission.application_id (not locked; opening_id is never updated by any command).
-- Lock order submission -> quota. No quota row = no limit. No vendor_id = no quota consumed.
-- A replay (same idempotency key) returns before the quota step: consumes nothing, writes no event.
create or replace function ats.fn_send_submission(p_submission_id uuid, p_expected_revision integer, p_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_sub ats.submission%rowtype;
  v_opening_id uuid;
  v_q ats.vendor_requisition_quota%rowtype;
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

  -- Replay: same key returns the original, no second event, no quota; checked before the revision guard.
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

  if v_sub.vendor_id is not null then
    select a.opening_id into v_opening_id from ats.candidate_application a
     where a.organization_id = v_org and a.id = v_sub.application_id;
    select * into v_q from ats.vendor_requisition_quota
     where organization_id = v_org and opening_id = v_opening_id and vendor_id = v_sub.vendor_id for update;
    if found then
      if v_q.consumed_count >= v_q.quota_limit then
        raise exception 'Vendor quota exhausted.' using errcode = '55000', hint = 'ATS_VENDOR_QUOTA_EXHAUSTED';
      end if;
      update ats.vendor_requisition_quota
         set consumed_count = consumed_count + 1, revision = revision + 1, updated_at = now()
       where organization_id = v_org and id = v_q.id
      returning * into v_q;
      insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
      values (v_org, 'VENDOR_QUOTA', v_q.id, 'QUOTA_CONSUMED', v_uid, v_corr,
              jsonb_build_object('quota_id', v_q.id, 'submission_id', v_sub.id, 'opening_id', v_opening_id, 'vendor_id', v_sub.vendor_id));
    end if;
  end if;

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

-- 8 fn_submit_scorecard (replaced: adds the audit row only) ------------------------------------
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
  -- ids only: no scores, recommendation or evidence text.
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW_SCORECARD', v_sc.id, 'SCORECARD_SUBMITTED', v_uid, v_corr,
          jsonb_build_object('scorecard_id', v_sc.id, 'interview_id', v_iv.id));

  return jsonb_build_object('entity', to_jsonb(v_sc), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 9 fn_decide_offer (replaced) ------------------------------------------------------------------
-- Changes vs reviewed: (a) APPROVED refused (42501, hint ATS_OFFER_SEPARATION_OF_DUTY) when the caller created the offer;
-- an offer with created_by NULL (not created via fn_create_offer: column default auth.uid() was null, i.e. a
-- service/postgres insert) is approvable — there is no creator to separate from. (b) a second ACCEPTED offer for the
-- same application raises ATS_OFFER_ALREADY_ACCEPTED (23505). (c) audit row. Everything else unchanged.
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
    when 'APPROVED'  then v_offer.status in ('DRAFT','PENDING_APPROVAL')
    when 'REJECTED'  then v_offer.status in ('DRAFT','PENDING_APPROVAL')
    when 'SENT'      then v_offer.status = 'APPROVED'
    when 'ACCEPTED'  then v_offer.status = 'SENT'
    when 'DECLINED'  then v_offer.status = 'SENT'
    when 'WITHDRAWN' then v_offer.status in ('DRAFT','PENDING_APPROVAL','APPROVED','SENT')
    else false end;
  if not v_ok then raise exception 'Decision not allowed from the current offer status.' using errcode = '55000'; end if;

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

-- ---------- ownership and grants ----------
do $$
declare s text;
begin
  foreach s in array array[
    'ats.fn_complete_interview(uuid,integer,text)',
    'ats.fn_create_offer(uuid,integer,text,numeric,numeric,text,text,date,date)',
    'ats.fn_submit_offer_for_approval(uuid,integer)',
    'ats.fn_send_submission(uuid,integer,uuid)',
    'ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)',
    'ats.fn_decide_offer(uuid,integer,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $$;
alter function ats.tg_scorecard_immutable_after_submit() owner to postgres;
-- Quota is consumed only through fn_send_submission now.
revoke execute on function ats.fn_reserve_vendor_quota(uuid,uuid,integer) from authenticated;

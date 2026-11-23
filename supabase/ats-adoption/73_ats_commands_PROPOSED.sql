-- Druthion ATS governed commands (schema `ats`). Additive: 10 security-definer functions, nothing else.
-- Pattern copied from live wfo.fn_cancel_leave_request; every function:
--   security definer, set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
-- Guard order: 1 must-change-password (42501) 2 active organization + auth.uid() (42501)
--   3 ats.fn_can(interface, action) (42501) 4 lock the target row FOR UPDATE filtered by organization (P0002;
--   another org's row is indistinguishable from none) 5 revision (40001) 6 state rules (55000) / validation (23514)
--   7 write; revision/updated_at bumped by hand on tables without ats.tg_touch_row
--   8 return jsonb {entity, revision, correlation_id, replayed}
-- Security definer bypasses RLS, so tenancy is enforced here by always filtering on v_org.
-- The ATS_* interface codes are not registered yet: every command fails closed (42501) until they are.
-- Lock order everywhere: opening -> candidate -> application -> submission/offer/interview -> quota.
-- No command creates an employee or sets handoff columns; scorecards never move stage or status.
-- Names stay schema-qualified even though ats is on the search_path.

-- 1 ---------------------------------------------------------------------------------------------
create or replace function ats.fn_create_application(p_candidate_id uuid, p_opening_id uuid)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_opening ats.job_opening%rowtype;
  v_candidate ats.candidate%rowtype;
  v_app ats.candidate_application%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_PIPELINE'], 'CREATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  -- Lock order: opening, then candidate (FOR SHARE: read, not written).
  select * into v_opening from ats.job_opening where organization_id = v_org and id = p_opening_id for share;
  if not found then raise exception 'Job opening not found.' using errcode = 'P0002'; end if;
  select * into v_candidate from ats.candidate where organization_id = v_org and id = p_candidate_id for share;
  if not found then raise exception 'Candidate not found.' using errcode = 'P0002'; end if;

  -- Replay: the unique (org, candidate, opening) row already exists -> return it, write nothing.
  select * into v_app from ats.candidate_application
   where organization_id = v_org and candidate_id = p_candidate_id and opening_id = p_opening_id;
  if not found then
    if v_candidate.status <> 'ACTIVE' then raise exception 'Candidate is not active.' using errcode = '55000'; end if;
    if v_opening.status <> 'OPEN' then raise exception 'Job opening is not open.' using errcode = '55000'; end if;
    begin
      insert into ats.candidate_application (organization_id, candidate_id, opening_id, current_stage, created_by)
      values (v_org, p_candidate_id, p_opening_id, 'SHORTLISTED', v_uid)
      returning * into v_app;
      insert into ats.stage_history (organization_id, application_id, from_stage, to_stage, reason, actor_auth_user_id, correlation_id)
      values (v_org, v_app.id, null, 'SHORTLISTED', 'Application created', v_uid, v_corr);
      return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', false);
    exception when unique_violation then
      -- A concurrent call won the race: fall through to replay of its row.
      select * into v_app from ats.candidate_application
       where organization_id = v_org and candidate_id = p_candidate_id and opening_id = p_opening_id;
    end;
  end if;

  select h.correlation_id into v_corr from ats.stage_history h
   where h.organization_id = v_org and h.application_id = v_app.id and h.from_stage is null
   order by h.created_at, h.id limit 1;
  return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', true);
end $$;

-- 2 ---------------------------------------------------------------------------------------------
create or replace function ats.fn_transition_stage(p_application_id uuid, p_expected_revision integer, p_to_stage text, p_reason text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app ats.candidate_application%rowtype;
  v_last ats.stage_history%rowtype;
  v_next text;
  v_from text;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_PIPELINE'], 'UPDATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;

  -- Replay: this caller already made exactly this move from p_expected_revision.
  select * into v_last from ats.stage_history
   where organization_id = v_org and application_id = v_app.id order by created_at desc, id desc limit 1;
  if v_app.current_stage = p_to_stage and p_expected_revision = v_app.revision - 1
     and v_last.to_stage = p_to_stage and v_last.actor_auth_user_id = v_uid then
    return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_last.correlation_id, 'replayed', true);
  end if;

  if p_expected_revision is distinct from v_app.revision then
    raise exception 'Application was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if p_to_stage is null or p_to_stage not in ('SHORTLISTED','RTR_DONE','SUBMITTED','INTERVIEW','OFFER','MOVED_TO_ONBOARDING') then
    raise exception 'Unknown stage.' using errcode = '23514';
  end if;
  if p_to_stage = 'MOVED_TO_ONBOARDING' then
    raise exception 'Onboarding handoff is a separate, separately authorized command.' using errcode = '55000';
  end if;
  if v_app.status <> 'ACTIVE' then raise exception 'Application is not active.' using errcode = '55000'; end if;
  if length(btrim(coalesce(p_reason, ''))) < 3 then
    raise exception 'A reason of at least 3 characters is required.' using errcode = '23514';
  end if;

  v_next := case v_app.current_stage
              when 'SHORTLISTED' then 'RTR_DONE' when 'RTR_DONE' then 'SUBMITTED'
              when 'SUBMITTED' then 'INTERVIEW' when 'INTERVIEW' then 'OFFER' end;
  if p_to_stage is distinct from v_next then
    raise exception 'Only the next forward stage is allowed.' using errcode = '55000';
  end if;

  if p_to_stage = 'RTR_DONE' and not exists (
       select 1 from ats.rtr_authorization r
        where r.organization_id = v_org and r.application_id = v_app.id and r.revoked_at is null
          and (r.valid_until is null or r.valid_until >= current_date)) then
    raise exception 'A valid right-to-represent authorization is required.' using errcode = '55000';
  elsif p_to_stage = 'SUBMITTED' and not exists (
       select 1 from ats.submission s
        where s.organization_id = v_org and s.application_id = v_app.id
          and s.status in ('SENT','ACKNOWLEDGED','VENDOR_REVIEW','CLIENT_SUBMITTED')) then
    raise exception 'A sent submission is required.' using errcode = '55000';
  elsif p_to_stage = 'OFFER' and not exists (
       select 1 from ats.interview i
         join ats.interview_scorecard sc on sc.organization_id = i.organization_id and sc.interview_id = i.id
        where i.organization_id = v_org and i.application_id = v_app.id
          and i.status in ('COMPLETED','FEEDBACK_DUE') and sc.submitted_at is not null) then
    raise exception 'A completed interview with a submitted scorecard is required.' using errcode = '55000';
  end if;

  v_from := v_app.current_stage;
  update ats.candidate_application
     set current_stage = p_to_stage, stage_entered_at = now(), revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_app.id
  returning * into v_app;
  insert into ats.stage_history (organization_id, application_id, from_stage, to_stage, reason, actor_auth_user_id, correlation_id)
  values (v_org, v_app.id, v_from, p_to_stage, btrim(p_reason), v_uid, v_corr);

  return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 3 ---------------------------------------------------------------------------------------------
-- signed_at, correlation_id and recorded_by are server-set, never client-supplied. Does not move the stage.
create or replace function ats.fn_sign_rtr(p_application_id uuid, p_consent_version text, p_consent_text_sha256 text, p_signer_legal_name text, p_signature_method text, p_evidence_sha256 text, p_evidence_storage_path text default null, p_valid_until date default null)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app ats.candidate_application%rowtype;
  v_rtr ats.rtr_authorization%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_PIPELINE'], 'UPDATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;

  if btrim(coalesce(p_consent_version, '')) = '' then raise exception 'Consent version is required.' using errcode = '23514'; end if;
  if btrim(coalesce(p_signer_legal_name, '')) = '' then raise exception 'Signer legal name is required.' using errcode = '23514'; end if;
  if coalesce(p_consent_text_sha256, '') !~ '^[0-9a-f]{64}$' or coalesce(p_evidence_sha256, '') !~ '^[0-9a-f]{64}$' then
    raise exception 'Hashes must be 64 lowercase hex characters.' using errcode = '23514';
  end if;
  if p_signature_method is null or p_signature_method not in ('TYPED_NAME','DOCUSIGN','ADOBE_SIGN','UPLOADED_COPY') then
    raise exception 'Unknown signature method.' using errcode = '23514';
  end if;

  -- Replay on unique (org, application, consent_version): same evidence returns it; different evidence never overwrites.
  select * into v_rtr from ats.rtr_authorization
   where organization_id = v_org and application_id = v_app.id and consent_version = p_consent_version;
  if found then
    if v_rtr.evidence_sha256 = p_evidence_sha256 then
      return jsonb_build_object('entity', to_jsonb(v_rtr), 'revision', v_app.revision, 'correlation_id', v_rtr.correlation_id, 'replayed', true);
    end if;
    raise exception 'This consent version is already signed with different evidence.' using errcode = '23505';
  end if;

  if v_app.status <> 'ACTIVE' then raise exception 'Application is not active.' using errcode = '55000'; end if;
  if v_app.current_stage not in ('SHORTLISTED','RTR_DONE') then
    raise exception 'RTR can only be signed at SHORTLISTED or RTR_DONE.' using errcode = '55000';
  end if;
  if p_valid_until is not null and p_valid_until < current_date then
    raise exception 'valid_until is in the past.' using errcode = '23514';
  end if;

  insert into ats.rtr_authorization (organization_id, application_id, consent_version, consent_text_sha256, signer_legal_name,
                                     signature_method, signed_at, valid_until, evidence_sha256, evidence_storage_path,
                                     correlation_id, recorded_by)
  values (v_org, v_app.id, p_consent_version, p_consent_text_sha256, btrim(p_signer_legal_name),
          p_signature_method, now(), p_valid_until, p_evidence_sha256, p_evidence_storage_path, v_corr, v_uid)
  returning * into v_rtr;

  return jsonb_build_object('entity', to_jsonb(v_rtr), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 4 ---------------------------------------------------------------------------------------------
-- Created READY or not at all (no stuck DRAFT). The snapshot is built server-side from candidate/opening/RTR.
-- p_expected_revision is the APPLICATION revision (the application is not modified).
create or replace function ats.fn_prepare_submission(p_application_id uuid, p_expected_revision integer, p_vendor_id uuid, p_recipient_contact_id uuid, p_bill_rate numeric, p_pay_rate numeric)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app ats.candidate_application%rowtype;
  v_opening ats.job_opening%rowtype;
  v_candidate ats.candidate%rowtype;
  v_rtr ats.rtr_authorization%rowtype;
  v_contact ats.vendor_contact%rowtype;
  v_sub ats.submission%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_SUBMISSION'], 'CREATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_app.revision then
    raise exception 'Application was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_app.status <> 'ACTIVE' then raise exception 'Application is not active.' using errcode = '55000'; end if;
  if v_app.current_stage <> 'RTR_DONE' then raise exception 'Application must be at RTR_DONE.' using errcode = '55000'; end if;

  select * into v_rtr from ats.rtr_authorization r
   where r.organization_id = v_org and r.application_id = v_app.id and r.revoked_at is null
     and (r.valid_until is null or r.valid_until >= current_date)
   order by r.signed_at desc limit 1;
  if not found then raise exception 'A valid right-to-represent authorization is required.' using errcode = '55000'; end if;

  select * into v_opening from ats.job_opening where organization_id = v_org and id = v_app.opening_id;
  select * into v_candidate from ats.candidate where organization_id = v_org and id = v_app.candidate_id;

  if p_vendor_id is null or (v_opening.vendor_id is not null and p_vendor_id <> v_opening.vendor_id) then
    raise exception 'Vendor must match the job opening vendor.' using errcode = '23514';
  end if;
  -- The vendor itself must belong to the caller's organization (a contact row alone does not prove it).
  -- An opening without a vendor still accepts any vendor of this organization (vendor chosen at submission time).
  if not exists (select 1 from mfin.vendor v where v.id = p_vendor_id and v.organization_id = v_org) then
    raise exception 'Vendor not found.' using errcode = 'P0002';
  end if;
  -- Contact must belong to this organization AND this vendor; tenancy of the vendor follows from it.
  select * into v_contact from ats.vendor_contact
   where organization_id = v_org and id = p_recipient_contact_id and vendor_id = p_vendor_id and status = 'ACTIVE';
  if not found or btrim(coalesce(v_contact.email, '')) = '' then
    raise exception 'An active recipient contact with an email for this vendor is required.' using errcode = '23514';
  end if;
  if p_bill_rate is null or p_pay_rate is null or p_bill_rate < 0 or p_pay_rate < 0 then
    raise exception 'Bill rate and pay rate are required and must not be negative.' using errcode = '23514';
  end if;

  begin
    insert into ats.submission (organization_id, application_id, vendor_id, recipient_contact_id, recipient_name, recipient_email,
                                bill_rate, pay_rate, rtr_authorization_id, status, payload_snapshot, created_by)
    values (v_org, v_app.id, p_vendor_id, v_contact.id, v_contact.full_name, v_contact.email,
            p_bill_rate, p_pay_rate, v_rtr.id, 'READY',
            jsonb_build_object(
              'candidate', jsonb_build_object('id', v_candidate.id, 'candidate_number', v_candidate.candidate_number,
                           'full_name', v_candidate.full_name, 'current_title', v_candidate.current_title,
                           'work_authorization', v_candidate.work_authorization, 'skills', v_candidate.skills,
                           'relevant_experience_years', v_candidate.relevant_experience_years,
                           'available_from', v_candidate.available_from, 'rate_unit', v_candidate.rate_unit),
              'opening', jsonb_build_object('id', v_opening.id, 'opening_code', v_opening.opening_code, 'title', v_opening.title,
                         'client_name', v_opening.client_name, 'vendor_requisition_ref', v_opening.vendor_requisition_ref,
                         'rate_unit', v_opening.rate_unit, 'currency_code', v_opening.currency_code),
              'rtr', jsonb_build_object('id', v_rtr.id, 'consent_version', v_rtr.consent_version, 'signed_at', v_rtr.signed_at,
                     'signature_method', v_rtr.signature_method, 'evidence_sha256', v_rtr.evidence_sha256),
              -- pay_rate is deliberately NOT in the snapshot: payload_snapshot is the vendor-facing payload and must
              -- never carry the internal pay rate. It stays in the submission.pay_rate column only.
              'bill_rate', p_bill_rate,
              'prepared_at', now(), 'prepared_by', v_uid),
            v_uid)
    returning * into v_sub;
  exception when unique_violation then
    -- submission_one_live_per_application_uidx: one live (not REJECTED/WITHDRAWN) submission per application.
    raise exception 'ATS_SUBMISSION_ALREADY_LIVE: this application already has a live submission.'
      using errcode = '23505', hint = 'ATS_SUBMISSION_ALREADY_LIVE';
  end;

  return jsonb_build_object('entity', to_jsonb(v_sub), 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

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

-- 6 ---------------------------------------------------------------------------------------------
create or replace function ats.fn_reserve_vendor_quota(p_opening_id uuid, p_vendor_id uuid, p_expected_revision integer)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_q ats.vendor_requisition_quota%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_VENDOR'], 'UPDATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  select * into v_q from ats.vendor_requisition_quota
   where organization_id = v_org and opening_id = p_opening_id and vendor_id = p_vendor_id for update;
  if not found then raise exception 'Vendor quota not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_q.revision then
    raise exception 'Quota was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_q.consumed_count >= v_q.quota_limit then
    raise exception 'Vendor quota exhausted.' using errcode = '55000';
  end if;

  update ats.vendor_requisition_quota
     set consumed_count = consumed_count + 1, revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_q.id
  returning * into v_q;

  return jsonb_build_object('entity', to_jsonb(v_q), 'revision', v_q.revision, 'correlation_id', v_corr, 'replayed', false,
                            'consumed', v_q.consumed_count, 'limit', v_q.quota_limit);
end $$;

-- 7 ---------------------------------------------------------------------------------------------
-- Legal moves: SENT->ACKNOWLEDGED->VENDOR_REVIEW->CLIENT_SUBMITTED->INTERVIEW->OFFER (one step forward),
-- plus REJECTED or WITHDRAWN from any sent-family status. DRAFT/READY/REJECTED/WITHDRAWN cannot be logged against.
-- actor_kind records who reported the change; actor_auth_user_id is always the recording user.
create or replace function ats.fn_log_submission_event(p_submission_id uuid, p_expected_revision integer, p_to_status text, p_actor_kind text, p_note text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_sub ats.submission%rowtype;
  v_from text;
  v_next text;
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
  if p_expected_revision is distinct from v_sub.revision then
    raise exception 'Submission was changed by someone else; reload and try again.' using errcode = '40001';
  end if;

  if p_to_status is null or p_to_status not in ('DRAFT','READY','SENT','ACKNOWLEDGED','VENDOR_REVIEW','CLIENT_SUBMITTED','INTERVIEW','OFFER','REJECTED','WITHDRAWN') then
    raise exception 'Unknown submission status.' using errcode = '23514';
  end if;
  if p_actor_kind is null or p_actor_kind not in ('RECRUITER','VENDOR','CANDIDATE','SYSTEM') then
    raise exception 'Unknown actor kind.' using errcode = '23514';
  end if;
  if btrim(coalesce(p_note, '')) = '' then raise exception 'A note is required.' using errcode = '23514'; end if;

  v_from := v_sub.status;
  if v_from in ('REJECTED','WITHDRAWN','DRAFT','READY') then
    raise exception 'Submission is not in a live sent status.' using errcode = '55000';
  end if;
  v_next := case v_from when 'SENT' then 'ACKNOWLEDGED' when 'ACKNOWLEDGED' then 'VENDOR_REVIEW'
              when 'VENDOR_REVIEW' then 'CLIENT_SUBMITTED' when 'CLIENT_SUBMITTED' then 'INTERVIEW'
              when 'INTERVIEW' then 'OFFER' end;
  if not (p_to_status = v_next or p_to_status in ('REJECTED','WITHDRAWN')) then
    raise exception 'Status move not allowed.' using errcode = '55000';
  end if;

  -- sent_at stays set: every target here is a sent-family or REJECTED/WITHDRAWN status, so the CHECK holds.
  update ats.submission
     set status = p_to_status,
         vendor_submitted_at = case when p_to_status = 'CLIENT_SUBMITTED' then now() else vendor_submitted_at end,
         revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_sub.id
  returning * into v_sub;
  insert into ats.submission_event (organization_id, submission_id, from_status, to_status, actor_kind, actor_auth_user_id, note, correlation_id)
  values (v_org, v_sub.id, v_from, p_to_status, p_actor_kind, v_uid, btrim(p_note), v_corr);

  return jsonb_build_object('entity', to_jsonb(v_sub), 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 8 ---------------------------------------------------------------------------------------------
create or replace function ats.fn_schedule_interview(p_application_id uuid, p_round_label text, p_mode text, p_starts_at timestamptz, p_ends_at timestamptz, p_timezone text, p_location_or_link text, p_panel jsonb)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_app ats.candidate_application%rowtype;
  v_iv ats.interview%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if v_uid is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if not coalesce(ats.fn_can(array['ATS_INTERVIEW'], 'CREATE'), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;

  -- FOR UPDATE (not written) serializes concurrent schedules of the same round.
  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;

  if btrim(coalesce(p_round_label, '')) = '' or p_mode is null or p_starts_at is null or p_ends_at is null
     or p_timezone is null or btrim(coalesce(p_location_or_link, '')) = '' or p_panel is null then
    raise exception 'All interview fields are required.' using errcode = '23514';
  end if;

  select * into v_iv from ats.interview
   where organization_id = v_org and application_id = v_app.id and round_label = btrim(p_round_label) and status <> 'CANCELLED'
   order by created_at limit 1;
  -- Same round, identical details -> replay. Any difference is refused: cancel/reschedule is not built yet,
  -- so a changed request must not silently succeed. A CANCELLED interview for the round does not block (filtered above).
  if found then
    if v_iv.starts_at = p_starts_at and v_iv.ends_at = p_ends_at and v_iv.mode is not distinct from p_mode
       and v_iv.timezone = p_timezone and v_iv.location_or_link is not distinct from btrim(p_location_or_link)
       and v_iv.panel_json is not distinct from p_panel then
      return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', true);
    end if;
    raise exception 'ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED: this round already has a scheduled interview with different details.'
      using errcode = '55000', hint = 'ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED';
  end if;

  if v_app.status <> 'ACTIVE' then raise exception 'Application is not active.' using errcode = '55000'; end if;
  if v_app.current_stage not in ('SUBMITTED','INTERVIEW') then
    raise exception 'Interviews can be scheduled only at SUBMITTED or INTERVIEW.' using errcode = '55000';
  end if;
  if p_mode not in ('PHONE','VIDEO','ONSITE') then raise exception 'Unknown interview mode.' using errcode = '23514'; end if;
  if p_starts_at >= p_ends_at then raise exception 'Interview must end after it starts.' using errcode = '23514'; end if;
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = p_timezone) then
    raise exception 'Unknown time zone.' using errcode = '23514';
  end if;
  if jsonb_typeof(p_panel) <> 'array' then raise exception 'Panel must be a JSON array.' using errcode = '23514'; end if;

  insert into ats.interview (organization_id, application_id, round_label, mode, starts_at, ends_at, timezone,
                             location_or_link, panel_json, status, created_by)
  values (v_org, v_app.id, btrim(p_round_label), p_mode, p_starts_at, p_ends_at, p_timezone,
          btrim(p_location_or_link), p_panel, 'SCHEDULED', v_uid)
  returning * into v_iv;

  return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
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

-- ---------- ownership and grants: postgres owns, authenticated executes ----------
do $$
declare s text;
begin
  foreach s in array array[
    'ats.fn_create_application(uuid,uuid)',
    'ats.fn_transition_stage(uuid,integer,text,text)',
    'ats.fn_sign_rtr(uuid,text,text,text,text,text,text,date)',
    'ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)',
    'ats.fn_send_submission(uuid,integer,uuid)',
    'ats.fn_reserve_vendor_quota(uuid,uuid,integer)',
    'ats.fn_log_submission_event(uuid,integer,text,text,text)',
    'ats.fn_schedule_interview(uuid,text,text,timestamptz,timestamptz,text,text,jsonb)',
    'ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)',
    'ats.fn_decide_offer(uuid,integer,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $$;

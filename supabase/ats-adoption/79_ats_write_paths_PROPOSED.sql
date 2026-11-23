-- Druthion ATS write paths (schema `ats`). PROPOSED -- NOT APPLIED anywhere. Follows 78_ats_rate_visibility_PROPOSED.sql.
-- 73-78 are never edited: this file only adds functions and widens the two audit_event CHECK lists (strict superset).
-- Same pattern as 73-75: security definer, set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
-- Guard order: must-change-password (42501) -> organization (42501) -> auth.uid() (42501) -> fn_can (42501)
--   -> lock parent-first, org-filtered (P0002) -> revision (40001) -> state (55000) / validation (23514).
--   Revision convention, same as 73-75 (`p_expected_revision is distinct from <row>.revision`): a NULL expected revision
--   never matches the NOT NULL revision column, so it is a stale write (40001), not a validation error (23514).
--   Parent-first is pinned by 79_..._VERIFY.sql (pg_get_functiondef: the interview lock precedes every child lock/write).
-- Every command writes exactly one ats.audit_event row; a replay writes none. detail = ids and status/state transitions ONLY
-- (never notes, ratings, scores, evidence text, metric values, rates or names).
-- None of these functions moves an application stage or an interview status: scores never make a hiring decision.
--
-- Functions:
--   J1 fn_create_assessment, fn_set_assessment_status         (ATS_INTERVIEW CREATE / UPDATE)
--   J2 fn_record_response                                      (ATS_INTERVIEW UPDATE; append-only)
--   J3 fn_record_screening_evidence                            (ATS_INTERVIEW UPDATE; one row per (interview, type))
--   J4 fn_request_rating_improvement, fn_advance_rating_request (ATS_INTERVIEW UPDATE)
--   J5 fn_sla_state (pure), fn_start/pause/resume/complete_sla_clock, fn_read_sla_clocks
--   J6 fn_record_vendor_metric                                 (ATS_VENDOR CREATE; insert-only; GROSS_BILLING/BILLED_HOURS
--      need rate visibility (42501, hint ATS_RATE_VISIBILITY_REQUIRED); value also masked in the return)
-- Rollback (rollbacks/79_...): always drops the functions; the audit CHECKs are narrowed back to 74 only when no audit
-- row uses a 79 value (otherwise they stay widened, with a NOTICE). Re-applying 79 after that is idempotent.
-- Schema facts this file relies on (dumped from scratch 2026-11-14, see task-j report):
--   * ats.interview_question has no interview_id: a response's question must belong to the caller's organization only.
--   * ats.vendor_metric_point.id is bigint but audit_event.entity_id is uuid: the metric audit row uses
--     entity_id = vendor_id and carries metric_point_id in detail.
--   * interview_assessment, interview_response, interview_screening_evidence and vendor_metric_point have no natural
--     replay key except screening evidence (interview_id, evidence_type) and the metric key; assessment creation and
--     responses are NOT idempotent by design (each call is a new row).

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
-- Session-local helpers (pg_temp, gone at disconnect). ARRAY['a', ...] is written so that pg_get_constraintdef prints
-- exactly the 74 form: CHECK ((col = ANY (ARRAY['a'::text, ...]))).
create function pg_temp.ats79_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats79_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  v_et74 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA'];
  v_ac74 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED'];
  v_et79 text[] := array['INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT'];
  v_ac79 text[] := array['ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED'];
  v_cur_et text; v_cur_ac text;
begin
  if to_regclass('ats.audit_event') is null then
    raise exception 'ATS79_PRECONDITION: ats.audit_event (74) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_can_see_rates()') is null then
    raise exception 'ATS79_PRECONDITION: ats.fn_can_see_rates() (78) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_can(text[],text)') is null or to_regprocedure('admin.fn_caller_organization_id()') is null
     or to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception 'ATS79_PRECONDITION: ats.fn_can or an admin guard helper is missing. Nothing was changed.' using errcode = '55000';
  end if;

  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';

  -- entity_type: 74 text -> replace with superset; superset text -> no-op; anything else -> refuse.
  if v_cur_et is not distinct from pg_temp.ats79_check_text('entity_type', v_et74) then
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                   pg_temp.ats79_array_sql(v_et74 || v_et79));
  elsif v_cur_et is distinct from pg_temp.ats79_check_text('entity_type', v_et74 || v_et79) then
    raise exception 'ATS79_PRECONDITION: audit_event_entity_type_check is neither the 74 nor the 79 definition: %. Nothing was changed.',
      v_cur_et using errcode = '55000';
  end if;
  if v_cur_ac is not distinct from pg_temp.ats79_check_text('action', v_ac74) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats79_array_sql(v_ac74 || v_ac79));
  elsif v_cur_ac is distinct from pg_temp.ats79_check_text('action', v_ac74 || v_ac79) then
    raise exception 'ATS79_PRECONDITION: audit_event_action_check is neither the 74 nor the 79 definition: %. Nothing was changed.',
      v_cur_ac using errcode = '55000';
  end if;
end $pre$;

-- 1a rate-visibility helper -----------------------------------------------------------------------------
-- SQL-standard body (`begin atomic`) on purpose: unlike plpgsql or a quoted SQL body, it is parsed at creation and
-- records a pg_depend row on ats.fn_can_see_rates(). So running 78's rollback before 79's fails cleanly
-- (2BP01 "cannot drop function ... because other objects depend on it") instead of silently breaking
-- fn_record_vendor_metric. 79's functions call THIS helper, never fn_can_see_rates directly. Internal: no client EXECUTE.
create or replace function ats.fn_can_see_rates_79()
returns boolean language sql stable
begin atomic
  select ats.fn_can_see_rates();
end;

-- 1 shared guard ----------------------------------------------------------------------------------------
-- The 73-75 guard prefix in one place: must-change-password -> organization -> auth.uid() -> fn_can. Returns the
-- caller's organization. Internal: no EXECUTE for authenticated (the definer commands call it as their owner).
create or replace function ats.fn_guard_79(p_codes text[], p_privilege text)
returns bigint language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare v_org bigint;
begin
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change required.' using errcode = '42501', hint = 'must_change_password';
  end if;
  v_org := admin.fn_caller_organization_id();
  if v_org is null then raise exception 'No active organization.' using errcode = '42501'; end if;
  if auth.uid() is null then raise exception 'Not authenticated.' using errcode = '42501'; end if;
  if p_codes is not null and not coalesce(ats.fn_can(p_codes, p_privilege), false) then
    raise exception 'Not permitted.' using errcode = '42501';
  end if;
  return v_org;
end $$;

-- Locks the interview (parent) of a J1-J4 write, org-filtered. Interview rows are the parent of assessments, responses,
-- screening evidence and rating requests; every command locks it first, then the child.
-- (Pinned by the VERIFY: in every J1-J4 command body fn_lock_interview_79( appears before the first `for update`
-- and before the first insert into / update of a child table. Do not reorder.)
create or replace function ats.fn_lock_interview_79(p_org bigint, p_interview_id uuid)
returns ats.interview language plpgsql security definer set search_path = ats, pg_temp as $$
declare v_iv ats.interview%rowtype;
begin
  select * into v_iv from ats.interview where organization_id = p_org and id = p_interview_id for update;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;
  return v_iv;
end $$;

-- 2 J1 assessments ---------------------------------------------------------------------------------------
-- Not idempotent by design: interview_assessment has no natural key besides its id, so each call is a new DRAFT.
create or replace function ats.fn_create_assessment(p_interview_id uuid, p_assessment_type text, p_title text,
  p_instructions text, p_time_limit_minutes integer)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'CREATE');
  v_uid uuid := auth.uid();
  v_iv ats.interview%rowtype;
  v_a ats.interview_assessment%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  v_iv := ats.fn_lock_interview_79(v_org, p_interview_id);
  if v_iv.status in ('CANCELLED','NO_SHOW') then
    raise exception 'Interview is cancelled or a no-show.' using errcode = '55000';
  end if;
  if p_assessment_type is null or p_assessment_type not in ('QUESTION_SET','LIVE_CODING','TAKE_HOME','DEBUGGING') then
    raise exception 'Unknown assessment type.' using errcode = '23514';
  end if;
  if btrim(coalesce(p_title, '')) = '' or btrim(coalesce(p_instructions, '')) = '' then
    raise exception 'Title and instructions are required.' using errcode = '23514';
  end if;
  if p_time_limit_minutes is not null and p_time_limit_minutes not between 5 and 240 then
    raise exception 'Time limit must be 5 to 240 minutes.' using errcode = '23514';
  end if;

  insert into ats.interview_assessment (organization_id, interview_id, assessment_type, title, instructions,
                                        time_limit_minutes, status, created_by)
  values (v_org, v_iv.id, p_assessment_type, btrim(p_title), btrim(p_instructions), p_time_limit_minutes, 'DRAFT', v_uid)
  returning * into v_a;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW_ASSESSMENT', v_a.id, 'ASSESSMENT_CREATED', v_uid, v_corr,
          jsonb_build_object('assessment_id', v_a.id, 'interview_id', v_iv.id, 'from_status', null, 'to_status', 'DRAFT'));
  return jsonb_build_object('entity', to_jsonb(v_a), 'revision', v_a.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- Map (from interview_assessment_status_check DRAFT,ASSIGNED,IN_PROGRESS,SUBMITTED,REVIEWED,CANCELLED):
--   DRAFT->ASSIGNED, ASSIGNED->IN_PROGRESS, IN_PROGRESS->SUBMITTED, SUBMITTED->REVIEWED;
--   DRAFT|ASSIGNED|IN_PROGRESS->CANCELLED. REVIEWED and CANCELLED are terminal. Nothing else.
create or replace function ats.fn_set_assessment_status(p_assessment_id uuid, p_expected_revision integer, p_to_status text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_iv_id uuid;
  v_a ats.interview_assessment%rowtype;
  v_from text;
  v_corr uuid := gen_random_uuid();
begin
  select a.interview_id into v_iv_id from ats.interview_assessment a where a.organization_id = v_org and a.id = p_assessment_id;
  if not found then raise exception 'Assessment not found.' using errcode = 'P0002'; end if;
  perform ats.fn_lock_interview_79(v_org, v_iv_id);
  select * into v_a from ats.interview_assessment
   where organization_id = v_org and id = p_assessment_id and interview_id = v_iv_id for update;
  if not found then raise exception 'Assessment not found.' using errcode = 'P0002'; end if;

  if p_expected_revision is distinct from v_a.revision then
    raise exception 'Assessment was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if p_to_status is null or p_to_status not in ('DRAFT','ASSIGNED','IN_PROGRESS','SUBMITTED','REVIEWED','CANCELLED') then
    raise exception 'Unknown assessment status.' using errcode = '23514';
  end if;
  if not ((v_a.status, p_to_status) in (('DRAFT','ASSIGNED'),('ASSIGNED','IN_PROGRESS'),('IN_PROGRESS','SUBMITTED'),
                                         ('SUBMITTED','REVIEWED'),('DRAFT','CANCELLED'),('ASSIGNED','CANCELLED'),
                                         ('IN_PROGRESS','CANCELLED'))) then
    raise exception 'Assessment status move not allowed.' using errcode = '55000';
  end if;

  v_from := v_a.status;
  update ats.interview_assessment set status = p_to_status, revision = revision + 1
   where organization_id = v_org and id = v_a.id
  returning * into v_a;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW_ASSESSMENT', v_a.id, 'ASSESSMENT_STATUS_CHANGED', v_uid, v_corr,
          jsonb_build_object('assessment_id', v_a.id, 'interview_id', v_iv_id, 'from_status', v_from, 'to_status', p_to_status));
  return jsonb_build_object('entity', to_jsonb(v_a), 'revision', v_a.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 3 J2 responses -----------------------------------------------------------------------------------------
-- Append-only (no revision column). The question is checked against the organization only: ats.interview_question is
-- an organization question bank with no interview_id. The assessment must belong to the same organization AND interview.
-- Not idempotent: each call is a new row. No effect on any stage or status.
create or replace function ats.fn_record_response(p_interview_id uuid, p_question_id uuid, p_assessment_id uuid,
  p_response_notes text, p_rating numeric, p_evidence_json jsonb)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_iv ats.interview%rowtype;
  v_r ats.interview_response%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  v_iv := ats.fn_lock_interview_79(v_org, p_interview_id);
  if p_question_id is not null
     and not exists (select 1 from ats.interview_question q where q.organization_id = v_org and q.id = p_question_id) then
    raise exception 'Question not found.' using errcode = 'P0002';
  end if;
  if p_assessment_id is not null
     and not exists (select 1 from ats.interview_assessment a
                      where a.organization_id = v_org and a.id = p_assessment_id and a.interview_id = v_iv.id) then
    raise exception 'Assessment not found for this interview.' using errcode = 'P0002';
  end if;
  if v_iv.status in ('CANCELLED','NO_SHOW') then
    raise exception 'Interview is cancelled or a no-show.' using errcode = '55000';
  end if;
  if p_question_id is null and p_assessment_id is null then
    raise exception 'A question or an assessment is required.' using errcode = '23514';
  end if;
  -- interview_response.rating is numeric(2,1): it would silently round 4.96 to 5.0 (or 4.25 to 4.3). Refuse any value
  -- the column would change instead of storing something the interviewer did not enter. The column is not widened.
  if p_rating is not null and (p_rating not between 0 and 5 or p_rating <> round(p_rating, 1)) then
    raise exception 'Rating must be between 0 and 5 with at most one decimal.' using errcode = '23514';
  end if;
  if p_evidence_json is not null and jsonb_typeof(p_evidence_json) <> 'object' then
    raise exception 'Evidence must be a JSON object.' using errcode = '23514';
  end if;

  insert into ats.interview_response (organization_id, interview_id, question_id, assessment_id, response_notes, rating,
                                      evidence_json, recorded_by)
  values (v_org, v_iv.id, p_question_id, p_assessment_id, p_response_notes, p_rating, coalesce(p_evidence_json, '{}'), v_uid)
  returning * into v_r;
  -- ids only: never notes, rating or evidence.
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW_RESPONSE', v_r.id, 'RESPONSE_RECORDED', v_uid, v_corr,
          jsonb_build_object('response_id', v_r.id, 'interview_id', v_iv.id, 'question_id', p_question_id,
                             'assessment_id', p_assessment_id));
  return jsonb_build_object('entity', to_jsonb(v_r), 'revision', null, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 4 J3 screening evidence --------------------------------------------------------------------------------
-- One row per (interview, evidence_type). First call inserts; an identical later call replays (no audit); a different
-- status/notes updates the row while the interview is open, and raises 55000 once the interview is COMPLETED,
-- CANCELLED or NO_SHOW (closed: evidence is immutable from then on). recorded_by/recorded_at are server-side.
-- Reads stay exactly as the core schema left them (interview_screening_evidence_read = ATS_INTERVIEW READ, org and
-- must-change-password restrictive policies); this file grants nothing on the table.
create or replace function ats.fn_record_screening_evidence(p_interview_id uuid, p_evidence_type text, p_status text, p_notes text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_iv ats.interview%rowtype;
  v_e ats.interview_screening_evidence%rowtype;
  v_from text;
  v_corr uuid := gen_random_uuid();
begin
  v_iv := ats.fn_lock_interview_79(v_org, p_interview_id);
  if p_evidence_type is null or p_evidence_type not in ('IDENTITY','LINKEDIN_RESUME','ENVIRONMENT','EMPLOYMENT_TIMELINE','DEPTH_PROBE') then
    raise exception 'Unknown evidence type.' using errcode = '23514';
  end if;
  if p_status is null or p_status not in ('NOT_STARTED','VERIFIED','MISMATCH','CONCERN','CLEARED') then
    raise exception 'Unknown evidence status.' using errcode = '23514';
  end if;

  select * into v_e from ats.interview_screening_evidence
   where organization_id = v_org and interview_id = v_iv.id and evidence_type = p_evidence_type for update;
  if found then
    if v_e.status = p_status and v_e.notes is not distinct from p_notes then
      return jsonb_build_object('entity', to_jsonb(v_e), 'revision', null, 'correlation_id', v_corr, 'replayed', true);
    end if;
    if v_iv.status in ('COMPLETED','CANCELLED','NO_SHOW') then
      raise exception 'Screening evidence is immutable once the interview is closed.' using errcode = '55000';
    end if;
    v_from := v_e.status;
    update ats.interview_screening_evidence set status = p_status, notes = p_notes, recorded_by = v_uid, recorded_at = now()
     where organization_id = v_org and id = v_e.id
    returning * into v_e;
  else
    if v_iv.status in ('COMPLETED','CANCELLED','NO_SHOW') then
      raise exception 'Screening evidence is immutable once the interview is closed.' using errcode = '55000';
    end if;
    insert into ats.interview_screening_evidence (organization_id, interview_id, evidence_type, status, notes, recorded_by)
    values (v_org, v_iv.id, p_evidence_type, p_status, p_notes, v_uid)
    returning * into v_e;
  end if;
  -- interview id, evidence type, from/to status only: never notes.
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW_SCREENING_EVIDENCE', v_e.id, 'SCREENING_EVIDENCE_RECORDED', v_uid, v_corr,
          jsonb_build_object('evidence_id', v_e.id, 'interview_id', v_iv.id, 'evidence_type', p_evidence_type,
                             'from_status', v_from, 'to_status', p_status));
  return jsonb_build_object('entity', to_jsonb(v_e), 'revision', null, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 5 J4 rating improvement requests ----------------------------------------------------------------------
-- recorded_score is SERVER-DERIVED: mean of the non-null dimension scores per SUBMITTED scorecard (submitted_at not null),
-- then the mean across those scorecards, rounded to numeric(3,2). A scorecard with no scores does not count.
-- hypothetical_lift (generated) is only ever a hypothesis: nothing here reads it or treats it as an outcome.
-- Never modifies a scorecard, an interview or an application. Not idempotent: each call is a new DRAFT.
create or replace function ats.fn_request_rating_improvement(p_interview_id uuid, p_target_score numeric)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_iv ats.interview%rowtype;
  v_score numeric;
  v_rq ats.rating_improvement_request%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  v_iv := ats.fn_lock_interview_79(v_org, p_interview_id);
  if v_iv.status in ('CANCELLED','NO_SHOW') then
    raise exception 'Interview is cancelled or a no-show.' using errcode = '55000';
  end if;
  select round(avg(c.card_mean), 2) into v_score
    from (select (select avg(x) from unnest(array[s.identity_score, s.depth_score, s.communication_score, s.technical_score]) x) card_mean
            from ats.interview_scorecard s
           where s.organization_id = v_org and s.interview_id = v_iv.id and s.submitted_at is not null) c;
  if v_score is null then
    raise exception 'The interview has no submitted scorecard with scores.' using errcode = '55000';
  end if;
  if p_target_score is null or p_target_score not between 0 and 5 or round(p_target_score, 2) <= v_score then
    raise exception 'Target score must be between 0 and 5 and above the recorded score.' using errcode = '23514';
  end if;

  insert into ats.rating_improvement_request (organization_id, interview_id, recorded_score, target_score, state, requested_by)
  values (v_org, v_iv.id, v_score, p_target_score, 'DRAFT', v_uid)
  returning * into v_rq;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'RATING_IMPROVEMENT_REQUEST', v_rq.id, 'RATING_REQUEST_CREATED', v_uid, v_corr,
          jsonb_build_object('request_id', v_rq.id, 'interview_id', v_iv.id, 'from_state', null, 'to_state', 'DRAFT'));
  return jsonb_build_object('entity', to_jsonb(v_rq), 'revision', v_rq.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- Map (from rating_improvement_request_state_check DRAFT,REQUESTED,DEFENSE_SCHEDULED,DECIDED,CANCELLED):
--   DRAFT->REQUESTED->DEFENSE_SCHEDULED->DECIDED; DRAFT|REQUESTED|DEFENSE_SCHEDULED->CANCELLED. DECIDED/CANCELLED terminal.
-- DECIDED requires non-blank p_notes (stored as decision_notes). p_notes is ignored on every other move (there is
-- no other notes column). requested_at is set when the request reaches REQUESTED.
create or replace function ats.fn_advance_rating_request(p_request_id uuid, p_expected_revision integer, p_to_state text, p_notes text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_iv_id uuid;
  v_rq ats.rating_improvement_request%rowtype;
  v_from text;
  v_corr uuid := gen_random_uuid();
begin
  select r.interview_id into v_iv_id from ats.rating_improvement_request r where r.organization_id = v_org and r.id = p_request_id;
  if not found then raise exception 'Rating request not found.' using errcode = 'P0002'; end if;
  perform ats.fn_lock_interview_79(v_org, v_iv_id);
  select * into v_rq from ats.rating_improvement_request
   where organization_id = v_org and id = p_request_id and interview_id = v_iv_id for update;
  if not found then raise exception 'Rating request not found.' using errcode = 'P0002'; end if;

  if p_expected_revision is distinct from v_rq.revision then
    raise exception 'Rating request was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if p_to_state is null or p_to_state not in ('DRAFT','REQUESTED','DEFENSE_SCHEDULED','DECIDED','CANCELLED') then
    raise exception 'Unknown rating request state.' using errcode = '23514';
  end if;
  if not ((v_rq.state, p_to_state) in (('DRAFT','REQUESTED'),('REQUESTED','DEFENSE_SCHEDULED'),('DEFENSE_SCHEDULED','DECIDED'),
                                        ('DRAFT','CANCELLED'),('REQUESTED','CANCELLED'),('DEFENSE_SCHEDULED','CANCELLED'))) then
    raise exception 'Rating request state move not allowed.' using errcode = '55000';
  end if;
  if p_to_state = 'DECIDED' and btrim(coalesce(p_notes, '')) = '' then
    raise exception 'Decision notes are required.' using errcode = '23514';
  end if;

  v_from := v_rq.state;
  update ats.rating_improvement_request
     set state = p_to_state,
         requested_at = case when p_to_state = 'REQUESTED' then now() else requested_at end,
         decision_notes = case when p_to_state = 'DECIDED' then btrim(p_notes) else decision_notes end,
         revision = revision + 1
   where organization_id = v_org and id = v_rq.id
  returning * into v_rq;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'RATING_IMPROVEMENT_REQUEST', v_rq.id, 'RATING_REQUEST_ADVANCED', v_uid, v_corr,
          jsonb_build_object('request_id', v_rq.id, 'interview_id', v_iv_id, 'from_state', v_from, 'to_state', p_to_state));
  return jsonb_build_object('entity', to_jsonb(v_rq), 'revision', v_rq.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 6 J5 SLA clocks ----------------------------------------------------------------------------------------
-- No per-tick writes: the state is derived. Commands store the state derived at write time; the read function
-- recomputes it at read time.
-- THRESHOLDS (controller default, flagged for owner review -- change them HERE only):
--   COMPLETED if completed_at set; else PAUSED if paused_at set; else BREACHED when now > due_at;
--   else CRITICAL from 90% of the starts_at..due_at window elapsed, WARNING from 75%, else HEALTHY.
create or replace function ats.fn_sla_state(p_starts_at timestamptz, p_due_at timestamptz, p_paused_at timestamptz,
  p_completed_at timestamptz, p_now timestamptz)
returns text language sql immutable set search_path = '' as $$
  select case
    when p_completed_at is not null then 'COMPLETED'
    when p_paused_at is not null then 'PAUSED'
    when p_now > p_due_at then 'BREACHED'
    when extract(epoch from p_now - p_starts_at) >= 0.90 * extract(epoch from p_due_at - p_starts_at) then 'CRITICAL'
    when extract(epoch from p_now - p_starts_at) >= 0.75 * extract(epoch from p_due_at - p_starts_at) then 'WARNING'
    else 'HEALTHY' end
$$;

-- entity_type -> interface (OPENING->ATS_OPENING; SUBMISSION, VENDOR_RESPONSE->ATS_SUBMISSION; INTERVIEW_FEEDBACK->ATS_INTERVIEW).
create or replace function ats.fn_sla_interface_79(p_entity_type text)
returns text language sql immutable set search_path = '' as $$
  select case p_entity_type when 'OPENING' then 'ATS_OPENING' when 'SUBMISSION' then 'ATS_SUBMISSION'
                            when 'VENDOR_RESPONSE' then 'ATS_SUBMISSION' when 'INTERVIEW_FEEDBACK' then 'ATS_INTERVIEW' end
$$;

-- Start: privilege <interface>:CREATE. The entity must exist in the caller's organization (OPENING->ats.job_opening,
-- SUBMISSION and VENDOR_RESPONSE->ats.submission, INTERVIEW_FEEDBACK->ats.interview). Identical replay (same
-- starts_at and due_at) returns the existing clock; anything else for an existing clock -> 55000.
create or replace function ats.fn_start_sla_clock(p_entity_type text, p_entity_id uuid, p_starts_at timestamptz, p_due_at timestamptz)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint;
  v_uid uuid := auth.uid();
  v_c ats.sla_clock%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  v_org := ats.fn_guard_79(null, null);
  if p_entity_type is null or ats.fn_sla_interface_79(p_entity_type) is null then
    raise exception 'Unknown SLA entity type.' using errcode = '23514';
  end if;
  perform ats.fn_guard_79(array[ats.fn_sla_interface_79(p_entity_type)], 'CREATE');
  if not (case p_entity_type
           when 'OPENING' then exists (select 1 from ats.job_opening j where j.organization_id = v_org and j.id = p_entity_id)
           when 'INTERVIEW_FEEDBACK' then exists (select 1 from ats.interview i where i.organization_id = v_org and i.id = p_entity_id)
           else exists (select 1 from ats.submission s where s.organization_id = v_org and s.id = p_entity_id) end) then
    raise exception 'SLA entity not found.' using errcode = 'P0002';
  end if;
  if p_starts_at is null or p_due_at is null or p_starts_at >= p_due_at then
    raise exception 'starts_at must be before due_at.' using errcode = '23514';
  end if;

  insert into ats.sla_clock (organization_id, entity_type, entity_id, starts_at, due_at, state)
  values (v_org, p_entity_type, p_entity_id, p_starts_at, p_due_at, ats.fn_sla_state(p_starts_at, p_due_at, null, null, now()))
  on conflict (organization_id, entity_type, entity_id) do nothing
  returning * into v_c;
  if not found then
    select * into v_c from ats.sla_clock
     where organization_id = v_org and entity_type = p_entity_type and entity_id = p_entity_id;
    if v_c.starts_at = p_starts_at and v_c.due_at = p_due_at then
      return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', true);
    end if;
    raise exception 'An SLA clock already exists for this entity.' using errcode = '55000';
  end if;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'SLA_CLOCK', v_c.id, 'SLA_CLOCK_STARTED', v_uid, v_corr,
          jsonb_build_object('clock_id', v_c.id, 'entity_type', p_entity_type, 'entity_id', p_entity_id,
                             'from_state', null, 'to_state', v_c.state));
  return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- Pause / resume / complete share one body. Privilege <interface of the clock's entity_type>:UPDATE. To avoid telling
-- an unprivileged caller whether a clock exists, the caller must first hold UPDATE on at least one SLA interface (42501),
-- then the clock is read unlocked (P0002), the clock-specific privilege is checked (42501), and only then locked.
--   PAUSE:    running (not paused, not completed) -> paused_at = now(), state PAUSED.
--   RESUME:   paused, not completed -> due_at += now() - paused_at, paused_at = null, state recomputed.
--   COMPLETE: not completed -> completed_at = now(), paused_at = null, state COMPLETED.
create or replace function ats.fn_sla_command_79(p_clock_id uuid, p_expected_revision integer, p_command text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_OPENING','ATS_SUBMISSION','ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_c ats.sla_clock%rowtype;
  v_from text;
  v_now timestamptz := now();
  v_corr uuid := gen_random_uuid();
begin
  -- Unlocked, org-scoped read of entity_type (never updated by any command) so the clock-specific privilege is checked
  -- BEFORE the row lock: an unprivileged caller never waits on, or holds, the lock.
  select * into v_c from ats.sla_clock where organization_id = v_org and id = p_clock_id;
  if not found then raise exception 'SLA clock not found.' using errcode = 'P0002'; end if;
  perform ats.fn_guard_79(array[ats.fn_sla_interface_79(v_c.entity_type)], 'UPDATE');
  select * into v_c from ats.sla_clock
   where organization_id = v_org and id = p_clock_id and entity_type = v_c.entity_type for update;
  if not found then raise exception 'SLA clock not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_c.revision then
    raise exception 'SLA clock was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_c.completed_at is not null
     or (p_command = 'PAUSE' and v_c.paused_at is not null)
     or (p_command = 'RESUME' and v_c.paused_at is null) then
    raise exception 'SLA clock move not allowed.' using errcode = '55000';
  end if;

  v_from := v_c.state;
  if p_command = 'PAUSE' then
    update ats.sla_clock set paused_at = v_now, state = 'PAUSED', revision = revision + 1
     where organization_id = v_org and id = v_c.id returning * into v_c;
  elsif p_command = 'RESUME' then
    update ats.sla_clock set due_at = due_at + (v_now - paused_at), paused_at = null,
           state = ats.fn_sla_state(starts_at, due_at + (v_now - paused_at), null, null, v_now), revision = revision + 1
     where organization_id = v_org and id = v_c.id returning * into v_c;
  else
    update ats.sla_clock set completed_at = v_now, paused_at = null, state = 'COMPLETED', revision = revision + 1
     where organization_id = v_org and id = v_c.id returning * into v_c;
  end if;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'SLA_CLOCK', v_c.id,
          case p_command when 'PAUSE' then 'SLA_CLOCK_PAUSED' when 'RESUME' then 'SLA_CLOCK_RESUMED' else 'SLA_CLOCK_COMPLETED' end,
          v_uid, v_corr,
          jsonb_build_object('clock_id', v_c.id, 'entity_type', v_c.entity_type, 'entity_id', v_c.entity_id,
                             'from_state', v_from, 'to_state', v_c.state));
  return jsonb_build_object('entity', to_jsonb(v_c), 'revision', v_c.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

create or replace function ats.fn_pause_sla_clock(p_clock_id uuid, p_expected_revision integer)
returns jsonb language sql security definer set search_path = ats, pg_temp as $$
  select ats.fn_sla_command_79(p_clock_id, p_expected_revision, 'PAUSE') $$;
create or replace function ats.fn_resume_sla_clock(p_clock_id uuid, p_expected_revision integer)
returns jsonb language sql security definer set search_path = ats, pg_temp as $$
  select ats.fn_sla_command_79(p_clock_id, p_expected_revision, 'RESUME') $$;
create or replace function ats.fn_complete_sla_clock(p_clock_id uuid, p_expected_revision integer)
returns jsonb language sql security definer set search_path = ats, pg_temp as $$
  select ats.fn_sla_command_79(p_clock_id, p_expected_revision, 'COMPLETE') $$;

-- Read: privilege <interface of p_entity_type>:READ, 1-200 ids, org-filtered; ids not found (or of another
-- organization) are simply absent. `state` is recomputed at read time; `stored_state` is what the last command stored.
create or replace function ats.fn_read_sla_clocks(p_entity_type text, p_ids uuid[])
returns jsonb language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare v_org bigint;
begin
  v_org := ats.fn_guard_79(null, null);
  if p_entity_type is null or ats.fn_sla_interface_79(p_entity_type) is null then
    raise exception 'Unknown SLA entity type.' using errcode = '23514';
  end if;
  perform ats.fn_guard_79(array[ats.fn_sla_interface_79(p_entity_type)], 'READ');
  if p_ids is null or coalesce(cardinality(p_ids), 0) not between 1 and 200 then
    raise exception 'p_ids must hold 1 to 200 ids' using errcode = '23514';
  end if;
  return coalesce((select jsonb_agg(to_jsonb(c) || jsonb_build_object(
                            'stored_state', c.state,
                            'state', ats.fn_sla_state(c.starts_at, c.due_at, c.paused_at, c.completed_at, now())) order by c.entity_id)
                     from ats.sla_clock c
                    where c.organization_id = v_org and c.entity_type = p_entity_type and c.entity_id = any (p_ids)), '[]'::jsonb);
end $$;

-- 7 J6 vendor metrics ------------------------------------------------------------------------------------
-- Immutable aggregates, insert-only. Key = (organization_id, vendor_id, metric_code, period_start, period_end).
-- Identical replay (same value after numeric(16,2) rounding and same source_revision) returns the existing row;
-- a different value or source for the same key -> 55000: corrections need a new period or a new source, never an edit.
-- GROSS_BILLING and BILLED_HOURS need rate visibility (78 rule, via ats.fn_can_see_rates_79()) BEFORE any lookup,
-- write or replay: otherwise a writer could confirm a hidden value by guessing (55000 vs replayed) or pre-empt the real
-- value by recording the period first. The return still masks the value (belt and braces).
-- The vendor row is not locked: the FK to mfin.vendor already key-share-locks it for the insert.
-- numeric_value is numeric(16,2): a value with more than 2 decimals (the column would round it) or with |value| >= 10^14
-- (the column would overflow, 22003) is refused with 23514 BEFORE the insert. So a stored value is always exactly the
-- value passed, and the replay comparison below never depends on rounding.
create or replace function ats.fn_record_vendor_metric(p_vendor_id uuid, p_metric_code text, p_period_start date,
  p_period_end date, p_numeric_value numeric, p_source_revision text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_VENDOR'], 'CREATE');
  v_uid uuid := auth.uid();
  v_m ats.vendor_metric_point%rowtype;
  v_replayed boolean := false;
  v_corr uuid := gen_random_uuid();
  v_entity jsonb;
begin
  if p_metric_code in ('GROSS_BILLING','BILLED_HOURS') and not ats.fn_can_see_rates_79() then
    raise exception 'Rate visibility is required to record billing metrics.'
      using errcode = '42501', hint = 'ATS_RATE_VISIBILITY_REQUIRED';
  end if;
  if not exists (select 1 from mfin.vendor v where v.organization_id = v_org and v.id = p_vendor_id) then
    raise exception 'Vendor not found.' using errcode = 'P0002';
  end if;
  if p_metric_code is null or p_metric_code not in ('BILLED_HOURS','GROSS_BILLING','CASHFLOW','TIMESHEET_COMPLIANCE') then
    raise exception 'Unknown metric code.' using errcode = '23514';
  end if;
  if p_period_start is null or p_period_end is null or p_period_start > p_period_end then
    raise exception 'period_start must not be after period_end.' using errcode = '23514';
  end if;
  if p_numeric_value is null or btrim(coalesce(p_source_revision, '')) = '' then
    raise exception 'A value and a source revision are required.' using errcode = '23514';
  end if;
  if abs(p_numeric_value) >= 1e14 or p_numeric_value <> round(p_numeric_value, 2) then
    raise exception 'Value must be below 10^14 in magnitude with at most two decimals.' using errcode = '23514';
  end if;

  insert into ats.vendor_metric_point (organization_id, vendor_id, metric_code, period_start, period_end, numeric_value, source_revision)
  values (v_org, p_vendor_id, p_metric_code, p_period_start, p_period_end, p_numeric_value, btrim(p_source_revision))
  on conflict (organization_id, vendor_id, metric_code, period_start, period_end) do nothing
  returning * into v_m;
  if not found then
    select * into v_m from ats.vendor_metric_point
     where organization_id = v_org and vendor_id = p_vendor_id and metric_code = p_metric_code
       and period_start = p_period_start and period_end = p_period_end;
    if v_m.numeric_value <> p_numeric_value::numeric(16,2) or v_m.source_revision <> btrim(p_source_revision) then
      raise exception 'Vendor metrics are immutable; record a new period or source instead.' using errcode = '55000';
    end if;
    v_replayed := true;
  else
    -- ids, metric code and period only: NEVER the value.
    insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
    values (v_org, 'VENDOR_METRIC_POINT', p_vendor_id, 'VENDOR_METRIC_RECORDED', v_uid, v_corr,
            jsonb_build_object('metric_point_id', v_m.id, 'vendor_id', p_vendor_id, 'metric_code', p_metric_code,
                               'period_start', p_period_start, 'period_end', p_period_end));
  end if;

  v_entity := to_jsonb(v_m);
  -- Unreachable today, kept as defence in depth: the ATS_RATE_VISIBILITY_REQUIRED guard at the top refuses every caller
  -- this branch would mask (a billing metric without rate visibility) before any lookup. It stays so that loosening
  -- that guard later can never return a hidden value.
  if v_m.metric_code in ('GROSS_BILLING','BILLED_HOURS') and not ats.fn_can_see_rates_79() then
    v_entity := v_entity || jsonb_build_object('numeric_value', null);
  end if;
  return jsonb_build_object('entity', v_entity, 'revision', null, 'correlation_id', v_corr, 'replayed', v_replayed);
end $$;

-- 8 ownership and grants ---------------------------------------------------------------------------------
do $own$
declare s text;
begin
  foreach s in array array[
    'ats.fn_create_assessment(uuid,text,text,text,integer)',
    'ats.fn_set_assessment_status(uuid,integer,text)',
    'ats.fn_record_response(uuid,uuid,uuid,text,numeric,jsonb)',
    'ats.fn_record_screening_evidence(uuid,text,text,text)',
    'ats.fn_request_rating_improvement(uuid,numeric)',
    'ats.fn_advance_rating_request(uuid,integer,text,text)',
    'ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz)',
    'ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz)',
    'ats.fn_pause_sla_clock(uuid,integer)',
    'ats.fn_resume_sla_clock(uuid,integer)',
    'ats.fn_complete_sla_clock(uuid,integer)',
    'ats.fn_read_sla_clocks(text,uuid[])',
    'ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
  -- Internal helpers: no EXECUTE for anyone but the owner.
  foreach s in array array[
    'ats.fn_guard_79(text[],text)', 'ats.fn_lock_interview_79(bigint,uuid)', 'ats.fn_can_see_rates_79()',
    'ats.fn_sla_interface_79(text)', 'ats.fn_sla_command_79(uuid,integer,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon, authenticated', s);
  end loop;
end $own$;

commit;

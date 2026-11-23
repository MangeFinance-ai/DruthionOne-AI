-- 94_ats_interview_panel_PROPOSED_rollback.sql
-- Inverse of 94. Restores ats.fn_submit_scorecard to the 74 body byte-for-byte (md5 checked after the restore; only when
-- the current body is exactly 94's or already 74's -- anything else is refused, nothing changed). ALWAYS drops
-- ats.fn_set_interview_panel and ats.interview_panelist (panel rows are configuration, not audit: they are lost; the
-- gate that read them is gone in the same transaction). The audit action CHECK is restored to the exact 99 text only when
-- it is exactly the 94 text and no audit row uses INTERVIEW_PANEL_SET; otherwise it is KEPT with a NOTICE (audit rows are
-- never deleted; re-applying 94 is idempotent on the widened text). Run this before 99's rollback. A re-run is a no-op.
begin;

create function pg_temp.ats94_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats94_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
declare
  v_ac99 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN'];
  v_ac94 text[] := array['INTERVIEW_PANEL_SET'];
  v_md5_74 constant text := '67a1b31ac3f569cbe7b2820d8e92a062';
  v_md5_94 constant text := 'a06aa8de3a742a4125b7156e8ebc0c27';
  v_cur text; v_cur_ac text; v_n bigint;
begin
  if to_regclass('ats.audit_event') is null then
    raise exception '94 rollback: ats.audit_event missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)') is not null then
    v_cur := md5(pg_get_functiondef('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)'::regprocedure));
    if v_cur not in (v_md5_74, v_md5_94) then
      raise exception '94 rollback: ats.fn_submit_scorecard is neither the 94 nor the 74 body (md5 %). Nothing was changed.', v_cur using errcode = '55000';
    end if;
  end if;
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event where action = any (v_ac94);
  if v_cur_ac is distinct from pg_temp.ats94_check_text('action', v_ac99 || v_ac94) then
    if v_cur_ac is distinct from pg_temp.ats94_check_text('action', v_ac99) then
      raise notice '94 rollback: the audit action CHECK is not exactly the 94 text; left as it is.';
    end if;
  elsif v_n > 0 then
    raise notice '94 rollback: % audit_event row(s) use INTERVIEW_PANEL_SET; the audit action CHECK stays widened on purpose (rows are never deleted). Re-applying 94 is idempotent.', v_n;
  else
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats94_array_sql(v_ac99));
  end if;
end $rb$;

-- 74's body, verbatim (supabase/ats-adoption/74_ats_commands_gaps_PROPOSED.sql, section 8).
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

drop function if exists ats.fn_set_interview_panel(uuid,integer,uuid[]);
drop table if exists ats.interview_panelist;

commit;

-- Druthion ATS: send refuses a revoked RTR + withdraw a READY submission (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable.
-- Live check 2026-11-17: fn_withdraw_ready_submission on live is this body WITHOUT its two inline comments (md5 a527579a...,
-- this file gives 90954bc8...); behaviour identical. fn_send_submission matches this file (8e671298...), so the rollback's md5 gate accepts live.
-- Follows 92_ats_rtr_revoke_quota_release_PROPOSED.sql (REQUIRED first: this file extends 92's audit CHECK lists).
-- Independent of 93 (no shared object, either order works); the harness applies it after 93. 73-79 and 90-93 are never edited.
-- Same pattern as 79/92: security definer, set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
--
--   a. ats.fn_send_submission(uuid,integer,uuid) is RE-CREATED (create or replace) from 74's body, changing NOTHING
--      except one declared variable and one block marked "99": after the submission lock, the replay, the revision and
--      the status checks (and before the quota step), the submission's RTR (submission.rtr_authorization_id ->
--      ats.rtr_authorization, org-filtered, read FOR SHARE) with revoked_at set refuses the send: 55000, hint
--      ATS_RTR_REVOKED. Nothing is written on refusal. A replay of an already SENT submission is unaffected (it returns
--      before the check). A submission with no RTR is unaffected (as in 74).
--      Preflight: md5(pg_get_functiondef) must be the 74 body (captured on scratch with 73-79 applied) or already the
--      99 body (re-run = same text, no-op); anything else is refused. The rollback restores the 74 body byte-for-byte.
--   b. ats.fn_withdraw_ready_submission(p_submission_id uuid, p_expected_revision integer, p_reason text)  ATS_SUBMISSION UPDATE
--      Guard (fn_guard_79) -> lock the submission row FOR UPDATE, org-filtered (P0002) -- the SAME single lock as 74's
--      fn_send_submission and 73's fn_log_submission_event (neither locks the application) -> revision (40001; NULL is
--      stale) -> reason (blank or > 500 characters 23514) -> state: only READY (anything else, including an already
--      withdrawn one, 55000; there is no replay). Sets status WITHDRAWN, sent_at stays NULL (the core CHECK allows it),
--      revision + 1. The vendor quota is NOT touched (nothing is consumed before send).
--      The reason (trimmed) is stored in ats.submission_event.note -- the submission's own event log, where
--      fn_log_submission_event already stores its notes -- and NEVER in the audit row.
--      One submission_event row (READY -> WITHDRAWN, actor_kind RECRUITER) and one audit row
--      (entity SUBMISSION, action SUBMISSION_WITHDRAWN, detail = submission_id, application_id, from/to status only).
--      Effects: 93's freeze ends for that candidate (sent_at null, status no longer READY); the application may get a
--      new submission (submission_one_live_per_application_uidx excludes WITHDRAWN).
--   Audit CHECKs (strict supersets of 92): entity_type + SUBMISSION; action + SUBMISSION_WITHDRAWN.
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * Withdrawing again is 55000, not a replay.
--   * Everyone who can read ats.submission_event can read the withdraw reason (as with fn_log_submission_event notes).
--   * HAZARD: 92's preflight accepts only the exact 91 or 92 CHECK text. Once a SUBMISSION_WITHDRAWN audit row exists,
--     99's rollback must keep the 99 CHECKs, and from then on 92 can NOT be re-applied after a 92 rollback (same class
--     as "never re-run 79 after 91"). Never roll back 92 once 99 has written audit rows.
-- Rollback (rollbacks/99_...): restores the 74 fn_send_submission body, drops fn_withdraw_ready_submission; narrows the
-- audit CHECKs back to the exact 92 text only when they are exactly the 99 text and no row uses a 99 value.
-- Rollback order for Gate 1: 99, 93, 92, 91, 90.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
create function pg_temp.ats99_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats99_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  v_et92 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION'];
  v_et99 text[] := array['SUBMISSION'];
  v_ac92 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED'];
  v_ac99 text[] := array['SUBMISSION_WITHDRAWN'];
  v_md5_74 constant text := '7446b3b9851711e9848d29d5ad772933';   -- 74 body, scratch PG 17 with 73-79 applied
  v_md5_99 constant text := '8e67129856bb7ea5a20ba22b055b3230';                            -- this file's body
  v_cur text; v_cur_et text; v_cur_ac text;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.submission') is null or to_regclass('ats.submission_event') is null
     or to_regclass('ats.rtr_authorization') is null then
    raise exception 'ATS99_PRECONDITION: ats.audit_event, ats.submission, ats.submission_event or ats.rtr_authorization is missing. Nothing was changed.'
      using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null or to_regprocedure('ats.fn_revoke_rtr(uuid,text)') is null then
    raise exception 'ATS99_PRECONDITION: ats.fn_guard_79 (79) or ats.fn_revoke_rtr (92) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_send_submission(uuid,integer,uuid)') is null then
    raise exception 'ATS99_PRECONDITION: ats.fn_send_submission(uuid,integer,uuid) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  v_cur := md5(pg_get_functiondef('ats.fn_send_submission(uuid,integer,uuid)'::regprocedure));
  if v_cur not in (v_md5_74, v_md5_99) then
    raise exception 'ATS99_PRECONDITION: ats.fn_send_submission is neither the 74 body nor the 99 body (md5 %). Nothing was changed.', v_cur
      using errcode = '55000';
  end if;

  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  -- Decide both before changing either: 92 text -> widen; 99 text -> no-op; anything else -> refuse.
  if v_cur_et is distinct from pg_temp.ats99_check_text('entity_type', v_et92)
     and v_cur_et is distinct from pg_temp.ats99_check_text('entity_type', v_et92 || v_et99) then
    raise exception 'ATS99_PRECONDITION: audit_event_entity_type_check is neither the 92 nor the 99 definition (apply 92 first): %. Nothing was changed.',
      v_cur_et using errcode = '55000';
  end if;
  if v_cur_ac is distinct from pg_temp.ats99_check_text('action', v_ac92)
     and v_cur_ac is distinct from pg_temp.ats99_check_text('action', v_ac92 || v_ac99) then
    raise exception 'ATS99_PRECONDITION: audit_event_action_check is neither the 92 nor the 99 definition (apply 92 first): %. Nothing was changed.',
      v_cur_ac using errcode = '55000';
  end if;
  if v_cur_et = pg_temp.ats99_check_text('entity_type', v_et92) then
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                   pg_temp.ats99_array_sql(v_et92 || v_et99));
  end if;
  if v_cur_ac = pg_temp.ats99_check_text('action', v_ac92) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats99_array_sql(v_ac92 || v_ac99));
  end if;
end $pre$;

-- 1a fn_send_submission (74's body + the "99" block; everything else byte-for-byte 74) --------------------
create or replace function ats.fn_send_submission(p_submission_id uuid, p_expected_revision integer, p_idempotency_key uuid)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_uid uuid := auth.uid();
  v_org bigint;
  v_sub ats.submission%rowtype;
  v_opening_id uuid;
  v_q ats.vendor_requisition_quota%rowtype;
  v_corr uuid := gen_random_uuid();
  v_rtr_revoked_at timestamptz;   -- 99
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

  -- 99: a revoked right-to-represent blocks the send. Checked here -- after the lock, the replay, the revision and the
  -- status checks, before the quota step -- so a refusal writes nothing (no event, no audit row, no quota change).
  -- FOR SHARE: a concurrent fn_revoke_rtr (which holds the RTR row FOR UPDATE) is waited for and its result is seen;
  -- a revoke that starts after this lock waits for the send to commit. No RTR on the submission = nothing to check.
  if v_sub.rtr_authorization_id is not null then
    select r.revoked_at into v_rtr_revoked_at from ats.rtr_authorization r
     where r.organization_id = v_org and r.id = v_sub.rtr_authorization_id for share;
    if v_rtr_revoked_at is not null then
      raise exception 'The candidate''s right-to-represent was revoked, so this submission cannot be sent.'
        using errcode = '55000', hint = 'ATS_RTR_REVOKED';
    end if;
  end if;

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

-- 1b fn_withdraw_ready_submission ------------------------------------------------------------------------
create or replace function ats.fn_withdraw_ready_submission(p_submission_id uuid, p_expected_revision integer, p_reason text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_SUBMISSION'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_sub ats.submission%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  -- Same single lock as fn_send_submission / fn_log_submission_event: the submission row, org-filtered.
  select * into v_sub from ats.submission where organization_id = v_org and id = p_submission_id for update;
  if not found then raise exception 'Submission not found.' using errcode = 'P0002'; end if;
  if p_expected_revision is distinct from v_sub.revision then
    raise exception 'Submission was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception 'A withdrawal reason is required.' using errcode = '23514'; end if;
  if char_length(btrim(p_reason)) > 500 then raise exception 'The withdrawal reason can be at most 500 characters.' using errcode = '23514'; end if;
  if v_sub.status <> 'READY' then
    raise exception 'Only a submission that is ready and not yet sent can be withdrawn here.' using errcode = '55000';
  end if;

  -- sent_at stays NULL: CHECK ((status in DRAFT,READY) = (sent_at is null) or status in REJECTED,WITHDRAWN) holds.
  update ats.submission set status = 'WITHDRAWN', revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_sub.id
  returning * into v_sub;
  insert into ats.submission_event (organization_id, submission_id, from_status, to_status, actor_kind, actor_auth_user_id, note, correlation_id)
  values (v_org, v_sub.id, 'READY', 'WITHDRAWN', 'RECRUITER', v_uid, btrim(p_reason), v_corr);
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'SUBMISSION', v_sub.id, 'SUBMISSION_WITHDRAWN', v_uid, v_corr,
          jsonb_build_object('submission_id', v_sub.id, 'application_id', v_sub.application_id, 'from_status', 'READY', 'to_status', 'WITHDRAWN'));
  return jsonb_build_object('entity', to_jsonb(v_sub), 'revision', v_sub.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_send_submission(uuid,integer,uuid)', 'ats.fn_withdraw_ready_submission(uuid,integer,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;

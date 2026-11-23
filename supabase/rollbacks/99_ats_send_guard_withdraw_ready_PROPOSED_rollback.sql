-- 99_ats_send_guard_withdraw_ready_PROPOSED_rollback.sql
-- Inverse of 99. Restores ats.fn_send_submission to the 74 body byte-for-byte (md5 checked after the restore; only
-- when the current body is exactly 99's or already 74's -- anything else is refused, nothing changed). ALWAYS drops
-- ats.fn_withdraw_ready_submission. The two ats.audit_event CHECKs:
--   * exactly the 99 text and no audit row uses SUBMISSION / SUBMISSION_WITHDRAWN -> restored to the exact 92 text;
--   * otherwise KEPT as they are on purpose, with a NOTICE (audit rows are never deleted). While they stay widened,
--     92 cannot be re-applied after its own rollback (92's preflight wants its exact text) -- see 99's header.
-- Data stays: withdrawn submissions remain WITHDRAWN, their submission_event rows remain. Run this before 93's rollback.
-- A re-run of this file is a no-op.
begin;

create function pg_temp.ats99_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats99_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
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
  v_md5_74 constant text := '7446b3b9851711e9848d29d5ad772933';
  v_md5_99 constant text := '8e67129856bb7ea5a20ba22b055b3230';
  v_cur text; v_cur_et text; v_cur_ac text; v_n bigint;
begin
  if to_regclass('ats.audit_event') is null then
    raise exception '99 rollback: ats.audit_event missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_send_submission(uuid,integer,uuid)') is not null then
    v_cur := md5(pg_get_functiondef('ats.fn_send_submission(uuid,integer,uuid)'::regprocedure));
    if v_cur not in (v_md5_74, v_md5_99) then
      raise exception '99 rollback: ats.fn_send_submission is neither the 99 nor the 74 body (md5 %). Nothing was changed.', v_cur
        using errcode = '55000';
    end if;
  end if;
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event where entity_type = any (v_et99) or action = any (v_ac99);
  if v_cur_et is distinct from pg_temp.ats99_check_text('entity_type', v_et92 || v_et99)
     or v_cur_ac is distinct from pg_temp.ats99_check_text('action', v_ac92 || v_ac99) then
    if v_cur_et is distinct from pg_temp.ats99_check_text('entity_type', v_et92)
       or v_cur_ac is distinct from pg_temp.ats99_check_text('action', v_ac92) then
      raise notice '99 rollback: the audit CHECKs are not exactly the 99 text; left as they are.';
    end if;
  elsif v_n > 0 then
    raise notice '99 rollback: % audit_event row(s) use a 99 entity_type/action; the audit CHECKs stay widened on purpose (rows are never deleted). 92 cannot be re-applied after its rollback while they do.', v_n;
  else
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                   pg_temp.ats99_array_sql(v_et92));
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats99_array_sql(v_ac92));
  end if;
end $rb$;

drop function if exists ats.fn_withdraw_ready_submission(uuid,integer,text);

-- 74's body, verbatim (supabase/ats-adoption/74_ats_commands_gaps_PROPOSED.sql, section 7).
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
alter function ats.fn_send_submission(uuid,integer,uuid) owner to postgres;
revoke all on function ats.fn_send_submission(uuid,integer,uuid) from public, anon;
grant execute on function ats.fn_send_submission(uuid,integer,uuid) to authenticated;

do $chk$
begin
  if md5(pg_get_functiondef('ats.fn_send_submission(uuid,integer,uuid)'::regprocedure)) <> '7446b3b9851711e9848d29d5ad772933' then
    raise exception '99 rollback: restored fn_send_submission is not the 74 body. Rolled back.' using errcode = '55000';
  end if;
end $chk$;

commit;

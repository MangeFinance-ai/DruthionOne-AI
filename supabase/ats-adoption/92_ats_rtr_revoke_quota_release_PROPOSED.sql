-- Druthion ATS RTR revoke + vendor quota release (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable.
-- Follows 91_ats_interview_cancel_reschedule_PROPOSED.sql (REQUIRED first: this file extends 91's audit action list).
-- 73-79 are never edited. This file adds two commands and widens the two audit_event CHECK lists (strict supersets):
-- entity_type + RTR_AUTHORIZATION; action + RTR_REVOKED, QUOTA_RELEASED. No table, column, policy or grant change.
-- Same pattern as 79: security definer, set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
-- Guard order (79's ats.fn_guard_79 for the first four): must-change-password (42501) -> organization (42501)
--   -> auth.uid() (42501) -> fn_can (42501) -> lock parent-first, org-filtered (P0002) -> validation (23514)
--   -> state (55000). Neither command takes an expected revision (rtr_authorization has no revision column; the
--   owner's fn_release_quota signature has none), so there is no 40001 path: the row lock is the only serialization.
-- Every command writes exactly one ats.audit_event row; a replay writes none. detail = ids, state change and counts
-- ONLY: never the reason text, a name or a rate.
--
--   fn_revoke_rtr(p_rtr_id uuid, p_reason text)                                   ATS_PIPELINE UPDATE
--     Locks the application, THEN the RTR row (73's order: application before its children). Reason required
--     (blank 23514), trimmed, stored in rtr_authorization.revoked_reason (the column exists) with revoked_at = now().
--     NOT in the audit row. Already revoked = replay: returns the stored row unchanged ("replayed": true), keeps the
--     first revoked_at/revoked_reason, writes no audit row. An expired RTR can still be revoked.
--     Existing submissions are NOT touched (a submission already prepared or sent with this RTR stays as it is).
--     A revoked RTR can never be used by a NEW fn_prepare_submission: 73's fn_prepare_submission already selects
--     its RTR with `r.revoked_at is null` (73 line 247), so it is NOT replaced here. The VERIFY pins that text and
--     the test proves it (prepare refused 55000 after the revoke, accepted again with a second, unrevoked RTR).
--   fn_release_quota(p_opening_id uuid, p_vendor_id uuid, p_count integer, p_reason text)   ATS_VENDOR UPDATE
--     Locks the quota row FOR UPDATE (same single lock as 73's fn_reserve_vendor_quota). p_count >= 1 (else 23514),
--     reason required (blank 23514). consumed_count is lowered by p_count; if p_count > consumed_count the call is
--     REFUSED with 55000 (never silently clamped to 0). revision + 1, updated_at = now(). quota_limit is not changed.
--     Two concurrent releases are serialized by the row lock: the second one re-reads the committed count
--     (tests/concurrency/run_release_quota.sh, a real two-session test).
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * fn_release_quota's reason is REQUIRED BUT STORED NOWHERE: vendor_requisition_quota has no reason column and
--     the audit rule forbids reason text in audit detail. Only the fact, the actor and the counts are kept.
--   * fn_release_quota has no idempotency key and no expected revision (owner's signature): a retried call releases
--     again. A stale screen can also release against a count it has not seen.
--   * Releasing is not tied to a submission: nothing checks WHICH consumption is being given back.
--   * Revoking an RTR does not withdraw, block or flag an existing READY/SENT submission that used it. A READY
--     submission prepared before the revoke can still be SENT (74's fn_send_submission does not re-check the RTR).
-- Rollback (rollbacks/92_...): drops the two functions. The audit CHECKs are narrowed back to the 91 state only when
-- they are exactly the 92 text and no audit row uses a 92 value; audit rows are never deleted. Run it before 91's.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
create function pg_temp.ats92_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats92_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  -- entity types: 74's four + 79's six (the live text). actions: 74's six + 79's eleven + 91's two.
  v_et79 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT'];
  v_et92 text[] := array['RTR_AUTHORIZATION'];
  v_ac91 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED'];
  v_ac92 text[] := array['RTR_REVOKED','QUOTA_RELEASED'];
  v_cur_et text; v_cur_ac text;
  v_def text;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.rtr_authorization') is null
     or to_regclass('ats.vendor_requisition_quota') is null then
    raise exception 'ATS92_PRECONDITION: ats.audit_event, ats.rtr_authorization or ats.vendor_requisition_quota is missing. Nothing was changed.'
      using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null then
    raise exception 'ATS92_PRECONDITION: ats.fn_guard_79(text[],text) (79) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  -- The "revoked RTR is never used by a new submission" rule lives in 73's fn_prepare_submission. Refuse to install
  -- a revoke command next to a prepare command that would ignore it.
  if to_regprocedure('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)') is null then
    raise exception 'ATS92_PRECONDITION: ats.fn_prepare_submission (73) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  v_def := lower(regexp_replace(pg_get_functiondef('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)'::regprocedure), '\s+', ' ', 'g'));
  if v_def !~ 'from ats\.rtr_authorization r where [^;]*r\.revoked_at is null' then
    raise exception 'ATS92_PRECONDITION: ats.fn_prepare_submission does not filter revoked RTRs (r.revoked_at is null). Nothing was changed.'
      using errcode = '55000';
  end if;

  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';

  -- Decide both before changing either: 79/91 text -> widen; 92 text -> no-op; anything else -> refuse.
  if v_cur_et is distinct from pg_temp.ats92_check_text('entity_type', v_et79)
     and v_cur_et is distinct from pg_temp.ats92_check_text('entity_type', v_et79 || v_et92) then
    raise exception 'ATS92_PRECONDITION: audit_event_entity_type_check is neither the 79 nor the 92 definition: %. Nothing was changed.',
      v_cur_et using errcode = '55000';
  end if;
  if v_cur_ac is distinct from pg_temp.ats92_check_text('action', v_ac91)
     and v_cur_ac is distinct from pg_temp.ats92_check_text('action', v_ac91 || v_ac92) then
    raise exception 'ATS92_PRECONDITION: audit_event_action_check is neither the 91 nor the 92 definition (apply 91 first): %. Nothing was changed.',
      v_cur_ac using errcode = '55000';
  end if;
  if v_cur_et = pg_temp.ats92_check_text('entity_type', v_et79) then
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                   pg_temp.ats92_array_sql(v_et79 || v_et92));
  end if;
  if v_cur_ac = pg_temp.ats92_check_text('action', v_ac91) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats92_array_sql(v_ac91 || v_ac92));
  end if;
end $pre$;

-- 1 fn_revoke_rtr ----------------------------------------------------------------------------------------
create or replace function ats.fn_revoke_rtr(p_rtr_id uuid, p_reason text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_PIPELINE'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_app_id uuid;
  v_app ats.candidate_application%rowtype;
  v_rtr ats.rtr_authorization%rowtype;
  v_corr uuid := gen_random_uuid();
begin
  select r.application_id into v_app_id from ats.rtr_authorization r where r.organization_id = v_org and r.id = p_rtr_id;
  if not found then raise exception 'Right-to-represent authorization not found.' using errcode = 'P0002'; end if;
  select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;
  if not found then raise exception 'Right-to-represent authorization not found.' using errcode = 'P0002'; end if;
  select * into v_rtr from ats.rtr_authorization
   where organization_id = v_org and id = p_rtr_id and application_id = v_app_id for update;
  if not found then raise exception 'Right-to-represent authorization not found.' using errcode = 'P0002'; end if;

  if btrim(coalesce(p_reason, '')) = '' then raise exception 'A revocation reason is required.' using errcode = '23514'; end if;
  if v_rtr.revoked_at is not null then
    return jsonb_build_object('entity', to_jsonb(v_rtr), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;

  update ats.rtr_authorization set revoked_at = now(), revoked_reason = btrim(p_reason)
   where organization_id = v_org and id = v_rtr.id
  returning * into v_rtr;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'RTR_AUTHORIZATION', v_rtr.id, 'RTR_REVOKED', v_uid, v_corr,
          jsonb_build_object('rtr_authorization_id', v_rtr.id, 'application_id', v_app_id, 'from_state', 'ACTIVE', 'to_state', 'REVOKED'));
  return jsonb_build_object('entity', to_jsonb(v_rtr), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 2 fn_release_quota -------------------------------------------------------------------------------------
create or replace function ats.fn_release_quota(p_opening_id uuid, p_vendor_id uuid, p_count integer, p_reason text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_VENDOR'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_q ats.vendor_requisition_quota%rowtype;
  v_from integer;
  v_corr uuid := gen_random_uuid();
begin
  select * into v_q from ats.vendor_requisition_quota
   where organization_id = v_org and opening_id = p_opening_id and vendor_id = p_vendor_id for update;
  if not found then raise exception 'Vendor quota not found.' using errcode = 'P0002'; end if;

  if p_count is null or p_count < 1 then raise exception 'The number to release must be 1 or more.' using errcode = '23514'; end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception 'A release reason is required.' using errcode = '23514'; end if;
  if p_count > v_q.consumed_count then
    raise exception 'Cannot release % when only % of this vendor quota is in use.', p_count, v_q.consumed_count using errcode = '55000';
  end if;

  v_from := v_q.consumed_count;
  update ats.vendor_requisition_quota
     set consumed_count = consumed_count - p_count, revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_q.id
  returning * into v_q;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'VENDOR_QUOTA', v_q.id, 'QUOTA_RELEASED', v_uid, v_corr,
          jsonb_build_object('quota_id', v_q.id, 'opening_id', v_q.opening_id, 'vendor_id', v_q.vendor_id,
                             'from_consumed_count', v_from, 'to_consumed_count', v_q.consumed_count, 'count', p_count));
  return jsonb_build_object('entity', to_jsonb(v_q), 'revision', v_q.revision, 'correlation_id', v_corr, 'replayed', false,
                            'consumed', v_q.consumed_count, 'limit', v_q.quota_limit);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_revoke_rtr(uuid,text)', 'ats.fn_release_quota(uuid,uuid,integer,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;

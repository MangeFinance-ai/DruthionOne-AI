-- Druthion ATS interview cancel / reschedule (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable. Follows 90_ats_vendor_list.
-- 73-79 are never edited. This file adds two commands, ONE nullable column (ats.interview.cancel_reason, owner
-- decision) with a named length CHECK, and widens audit_event_action_check by two actions (strict superset of 79's).
-- Same pattern as 79: security definer, set search_path = ats, pg_temp, owner postgres, EXECUTE to authenticated only.
-- Guard order (79's ats.fn_guard_79 for the first four): must-change-password (42501) -> organization (42501)
--   -> auth.uid() (42501) -> fn_can ATS_INTERVIEW UPDATE (42501) -> lock application THEN interview, org-filtered
--   (P0002; same order as 75's fn_complete_interview: unlocked read of the parent id, lock parent, lock child with
--   re-check) -> revision (40001; a NULL expected revision is a stale write) -> validation (23514) -> state (55000).
--   The lock order is pinned by 91_..._VERIFY.sql. Do not reorder.
-- Every command writes exactly one ats.audit_event row (entity INTERVIEW); a replay writes none.
-- detail = interview_id, application_id, from_status, to_status ONLY: never the cancel reason, a time, a link or a name.
--
--   fn_cancel_interview(p_interview_id uuid, p_expected_revision integer, p_reason text)
--     Only from SCHEDULED (anything else 55000) -> CANCELLED. The reason is required (blank 23514), trimmed, at most
--     500 characters (longer 23514, checked before the update) and stored in ats.interview.cancel_reason. It is NOT
--     written to the audit row. Allowed whatever the application status is (a rejected/withdrawn application's
--     interview must still be cancellable). No replay: a second cancel is 40001 (old revision) or 55000 (new one).
--   fn_reschedule_interview(p_interview_id uuid, p_expected_revision integer, p_starts_at timestamptz,
--                           p_ends_at timestamptz, p_timezone text, p_location_or_link text)
--     Only from SCHEDULED (else 55000) and only while the application is ACTIVE (else 55000, as fn_schedule_interview
--     and fn_complete_interview require). Status STAYS SCHEDULED. All four values required, location non-blank,
--     ends after starts, time zone known to pg_timezone_names (each 23514 -- the same checks as 73's
--     fn_schedule_interview). Identical values with the current revision = replay (no write, no audit row).
--     round_label, mode and panel_json are not changed.
--
-- cancel_reason column (OWNER DECISION, applied): text, nullable, CHECK interview_cancel_reason_length_check
--   (char_length <= 500). No grant is added or changed: the core schema grants table-level SELECT on ats.interview to
--   authenticated, so the new column is readable under that existing grant and the existing policies
--   (interview_read = ATS_INTERVIEW | ATS_PIPELINE | ATS_CANDIDATE | ATS_DASHBOARD READ, plus the organization and
--   must-change-password restrictive policies). authenticated still has no INSERT/UPDATE on the table.
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * The interview status 'RESCHEDULED' is still never written by any command; a REQUESTED or RESCHEDULED interview
--     cannot be cancelled or rescheduled by these commands (the owner said SCHEDULED only).
--   * Cancel ignores the application status; reschedule requires ACTIVE.
--   * Everyone who can read interviews (four interfaces above) can read the cancel reason.
--   * Re-running 79 after 91 is refused by 79's own preflight (it does not know the 91 CHECK text). 79 is already
--     applied; never re-run it once 91 is in.
-- Rollback (rollbacks/91_...): drops the two functions, then the constraint and the column (stored cancel reasons
-- are LOST; a NOTICE says how many). The audit CHECK is narrowed back to 79's text only when it is exactly the 91
-- text and no audit row uses a 91 action; audit rows are never deleted. Run 92's rollback before this one.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
-- Same construction as 79: ARRAY['a', ...] so that pg_get_constraintdef prints CHECK ((col = ANY (ARRAY['a'::text, ...]))).
create function pg_temp.ats91_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats91_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  -- 79 = the 6 actions of 74 followed by the 11 of 79 (the live text, controller dump 2026-11-15).
  v_ac79 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED'];
  v_ac91 text[] := array['INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED'];
  v_cur text;
  v_con text;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.interview') is null then
    raise exception 'ATS91_PRECONDITION: ats.audit_event (74) or ats.interview is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null then
    raise exception 'ATS91_PRECONDITION: ats.fn_guard_79(text[],text) (79) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check'
                    and pg_get_constraintdef(oid) like '%''INTERVIEW''::text%') then
    raise exception 'ATS91_PRECONDITION: audit_event_entity_type_check does not allow INTERVIEW. Nothing was changed.' using errcode = '55000';
  end if;
  -- cancel_reason: absent (add it below) or already exactly ours; anything else of that name is refused.
  if exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'cancel_reason' and not attisdropped
                and (atttypid <> 'text'::regtype or attnotnull)) then
    raise exception 'ATS91_PRECONDITION: ats.interview.cancel_reason exists but is not nullable text. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_con from pg_constraint
   where conrelid = 'ats.interview'::regclass and conname = 'interview_cancel_reason_length_check';
  if v_con is not null and v_con <> 'CHECK ((char_length(cancel_reason) <= 500))' then
    raise exception 'ATS91_PRECONDITION: interview_cancel_reason_length_check exists with another definition: %. Nothing was changed.', v_con
      using errcode = '55000';
  end if;

  select pg_get_constraintdef(oid) into v_cur from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  -- action: 79 text -> replace with the superset; text that already starts with the 79+91 list (91 itself, or 91
  -- followed by a later migration's actions) -> no-op; anything else -> refuse.
  if v_cur is not distinct from pg_temp.ats91_check_text('action', v_ac79) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats91_array_sql(v_ac79 || v_ac91));
  elsif v_cur is null
        or not starts_with(v_cur, left(pg_temp.ats91_check_text('action', v_ac79 || v_ac91),
                                       length(pg_temp.ats91_check_text('action', v_ac79 || v_ac91)) - 4)) then
    raise exception 'ATS91_PRECONDITION: audit_event_action_check is neither the 79 definition nor a 91 superset: %. Nothing was changed.',
      v_cur using errcode = '55000';
  end if;
end $pre$;

-- 1 cancel_reason ----------------------------------------------------------------------------------------
-- Nullable, no default: existing rows stay NULL, no table rewrite. No grant statement on purpose (see header).
alter table ats.interview add column if not exists cancel_reason text;
do $con$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'ats.interview'::regclass and conname = 'interview_cancel_reason_length_check') then
    alter table ats.interview add constraint interview_cancel_reason_length_check check (char_length(cancel_reason) <= 500);
  end if;
end $con$;

-- 2 fn_cancel_interview ----------------------------------------------------------------------------------
create or replace function ats.fn_cancel_interview(p_interview_id uuid, p_expected_revision integer, p_reason text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_app_id uuid;
  v_iv ats.interview%rowtype;
  v_from text;
  v_reason text := btrim(coalesce(p_reason, ''));
  v_corr uuid := gen_random_uuid();
begin
  select i.application_id into v_app_id from ats.interview i where i.organization_id = v_org and i.id = p_interview_id;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;
  perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;
  select * into v_iv from ats.interview
   where organization_id = v_org and id = p_interview_id and application_id = v_app_id for update;
  if not found then raise exception 'Interview not found.' using errcode = 'P0002'; end if;

  if p_expected_revision is distinct from v_iv.revision then
    raise exception 'Interview was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_reason = '' then raise exception 'A cancellation reason is required.' using errcode = '23514'; end if;
  if char_length(v_reason) > 500 then
    raise exception 'The cancellation reason must be 500 characters or fewer.' using errcode = '23514';
  end if;
  if v_iv.status <> 'SCHEDULED' then
    raise exception 'Only a scheduled interview can be cancelled.' using errcode = '55000';
  end if;

  v_from := v_iv.status;
  update ats.interview set status = 'CANCELLED', cancel_reason = v_reason, revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_iv.id
  returning * into v_iv;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW', v_iv.id, 'INTERVIEW_CANCELLED', v_uid, v_corr,
          jsonb_build_object('interview_id', v_iv.id, 'application_id', v_app_id, 'from_status', v_from, 'to_status', 'CANCELLED'));
  return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

-- 3 fn_reschedule_interview ------------------------------------------------------------------------------
create or replace function ats.fn_reschedule_interview(p_interview_id uuid, p_expected_revision integer,
  p_starts_at timestamptz, p_ends_at timestamptz, p_timezone text, p_location_or_link text)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_app_id uuid;
  v_app ats.candidate_application%rowtype;
  v_iv ats.interview%rowtype;
  v_corr uuid := gen_random_uuid();
begin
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
  if p_starts_at is null or p_ends_at is null or p_timezone is null or btrim(coalesce(p_location_or_link, '')) = '' then
    raise exception 'Start, end, time zone and location or link are required.' using errcode = '23514';
  end if;
  if p_starts_at >= p_ends_at then raise exception 'Interview must end after it starts.' using errcode = '23514'; end if;
  if not exists (select 1 from pg_catalog.pg_timezone_names where name = p_timezone) then
    raise exception 'Unknown time zone.' using errcode = '23514';
  end if;
  if v_iv.status <> 'SCHEDULED' then
    raise exception 'Only a scheduled interview can be rescheduled.' using errcode = '55000';
  end if;
  if v_app.status <> 'ACTIVE' then raise exception 'Application must be active.' using errcode = '55000'; end if;

  if v_iv.starts_at = p_starts_at and v_iv.ends_at = p_ends_at and v_iv.timezone = p_timezone
     and v_iv.location_or_link is not distinct from btrim(p_location_or_link) then
    return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;

  update ats.interview
     set starts_at = p_starts_at, ends_at = p_ends_at, timezone = p_timezone, location_or_link = btrim(p_location_or_link),
         revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_iv.id
  returning * into v_iv;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW', v_iv.id, 'INTERVIEW_RESCHEDULED', v_uid, v_corr,
          jsonb_build_object('interview_id', v_iv.id, 'application_id', v_app_id, 'from_status', 'SCHEDULED', 'to_status', 'SCHEDULED'));
  return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_cancel_interview(uuid,integer,text)',
                           'ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;

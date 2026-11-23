-- Druthion ATS interview panel authorization (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable.
-- Follows 99_ats_send_guard_withdraw_ready_PROPOSED.sql (REQUIRED first: this file extends 99's audit action list).
-- 73-79, 90-93 and 99 are never edited. Same pattern as 79/92/99: security definer, set search_path = ats, pg_temp,
-- owner postgres, EXECUTE to authenticated only; guard order must-change-password -> organization -> auth.uid() ->
-- ats.fn_can (all in ats.fn_guard_79) -> lock parent-first, org-filtered (P0002) -> revision (40001) -> validation
-- (23514) -> state (55000). One audit row per command (ids and counts only); a replay writes none.
--
--   a. TABLE ats.interview_panelist (organization_id, interview_id, auth_user_id, added_by, created_at;
--      primary key (organization_id, interview_id, auth_user_id); FK (organization_id, interview_id) -> ats.interview).
--      Same RLS as the other interview tables: enabled + forced, restrictive active-organization and
--      must-change-password policies, SELECT for ATS_INTERVIEW READ, NO insert/update/delete policy and no table
--      privilege beyond SELECT: rows are written only by fn_set_interview_panel.
--   b. ats.fn_set_interview_panel(p_interview_id uuid, p_expected_revision integer, p_panelists uuid[])  ATS_INTERVIEW UPDATE
--      REPLACES the interview's panel with the given set (duplicates collapse; an empty array clears the panel).
--      Locks the application, then the interview (91's order), org-filtered. Stale or NULL revision 40001 (before
--      validation). NULL array, a NULL element or more than 20 distinct people 23514. Only a REQUESTED, SCHEDULED or
--      RESCHEDULED interview can have its panel changed (55000 otherwise). The same set again = replay: returns
--      "replayed": true, writes nothing, does not bump the revision. A real change deletes the removed rows, inserts the
--      added ones, bumps interview.revision + updated_at and writes ONE audit row (entity INTERVIEW, action
--      INTERVIEW_PANEL_SET, detail = interview_id, application_id, from_count, to_count: never the people).
--   c. ats.fn_submit_scorecard is RE-CREATED (create or replace) from 74's body, changing NOTHING except one block
--      marked "94": after the replay / immutability and cancelled / no-show checks and before the insert, if the
--      interview has ANY panelist and the caller is not one, refuse 42501 (hint ATS_NOT_ON_PANEL); nothing is written.
--      An interview with no panelist rows behaves EXACTLY as before (backward compatible: panels are opt-in).
--      Preflight: md5(pg_get_functiondef) must be 74's body or already 94's body (re-run = no-op); anything else refused.
--   Audit CHECK: action + INTERVIEW_PANEL_SET (strict superset of 99's list; entity_type unchanged: INTERVIEW exists).
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * Only the SCORECARD is gated by the panel. 79's evidence / assessment / response / rating commands are NOT, and
--     neither is fn_complete_interview: a non-panelist with ATS_INTERVIEW UPDATE can still record those.
--   * fn_set_interview_panel does NOT check that a panelist is a member of the organization or holds ATS_INTERVIEW:
--     no existing helper can test another user's grants (fn_has_interface_privilege_in_org reads the CALLER). A panelist
--     who lacks ATS_INTERVIEW UPDATE still cannot submit (fn_can runs first), so the panel only narrows access.
--   * interview.panel_json (73's free-text names) is untouched and is NOT synchronized with this table.
--   * A scorecard already submitted by someone later removed from the panel stays (scorecards are immutable).
--   * Setting a panel does not notify anyone; clearing the panel re-opens scorecards to every ATS_INTERVIEW UPDATE holder.
-- Rollback (rollbacks/94_...): restores 74's fn_submit_scorecard body byte-for-byte, drops fn_set_interview_panel and the
-- table (panel rows are lost: they are configuration, not audit; audit rows are never deleted) and narrows the action
-- CHECK back to the exact 99 text only when it is exactly the 94 text and no audit row uses INTERVIEW_PANEL_SET.
-- Rollback order: 94, 99, 93, 92, 91, 90.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
create function pg_temp.ats94_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats94_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  v_ac99 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN'];
  v_ac94 text[] := array['INTERVIEW_PANEL_SET'];
  v_md5_74 constant text := '67a1b31ac3f569cbe7b2820d8e92a062';   -- 74 body, scratch PG 17 with 73-79 applied
  v_md5_94 constant text := 'a06aa8de3a742a4125b7156e8ebc0c27';                            -- this file's body
  v_cur text; v_cur_ac text;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.interview') is null or to_regclass('ats.interview_scorecard') is null then
    raise exception 'ATS94_PRECONDITION: ats.audit_event, ats.interview or ats.interview_scorecard is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null or to_regprocedure('ats.fn_withdraw_ready_submission(uuid,integer,text)') is null then
    raise exception 'ATS94_PRECONDITION: ats.fn_guard_79 (79) or ats.fn_withdraw_ready_submission (99) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)') is null then
    raise exception 'ATS94_PRECONDITION: ats.fn_submit_scorecard is missing. Nothing was changed.' using errcode = '55000';
  end if;
  v_cur := md5(pg_get_functiondef('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)'::regprocedure));
  if v_cur not in (v_md5_74, v_md5_94) then
    raise exception 'ATS94_PRECONDITION: ats.fn_submit_scorecard is neither the 74 body nor the 94 body (md5 %). Nothing was changed.', v_cur
      using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_cur_ac is distinct from pg_temp.ats94_check_text('action', v_ac99)
     and v_cur_ac is distinct from pg_temp.ats94_check_text('action', v_ac99 || v_ac94) then
    raise exception 'ATS94_PRECONDITION: audit_event_action_check is neither the 99 nor the 94 definition (apply 99 first): %. Nothing was changed.',
      v_cur_ac using errcode = '55000';
  end if;
  if v_cur_ac = pg_temp.ats94_check_text('action', v_ac99) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats94_array_sql(v_ac99 || v_ac94));
  end if;
end $pre$;

-- 1 table ------------------------------------------------------------------------------------------------
do $tbl$
begin
  if to_regclass('ats.interview_panelist') is null then
    create table ats.interview_panelist (
      organization_id bigint not null,
      interview_id uuid not null,
      auth_user_id uuid not null,
      added_by uuid default auth.uid(),
      created_at timestamptz not null default now(),
      primary key (organization_id, interview_id, auth_user_id),
      foreign key (organization_id, interview_id) references ats.interview (organization_id, id)
    );
    alter table ats.interview_panelist enable row level security;
    alter table ats.interview_panelist force row level security;
    revoke all on ats.interview_panelist from public, anon, authenticated;
    grant select on ats.interview_panelist to authenticated;
    grant all on ats.interview_panelist to service_role;
    create policy active_organization_only on ats.interview_panelist as restrictive for all to authenticated
      using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()));
    create policy must_change_password_guard on ats.interview_panelist as restrictive for all to authenticated
      using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
    create policy interview_panelist_read on ats.interview_panelist for select to authenticated
      using ((select ats.fn_can(array['ATS_INTERVIEW']::text[], 'READ')));
  end if;
end $tbl$;

-- 2 fn_set_interview_panel -------------------------------------------------------------------------------
create or replace function ats.fn_set_interview_panel(p_interview_id uuid, p_expected_revision integer, p_panelists uuid[])
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'UPDATE');
  v_uid uuid := auth.uid();
  v_app_id uuid;
  v_iv ats.interview%rowtype;
  v_new uuid[];
  v_old uuid[];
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
  if p_panelists is null or exists (select 1 from unnest(p_panelists) u(x) where x is null) then
    raise exception 'The panel must be a list of people (it may be empty).' using errcode = '23514';
  end if;
  select coalesce(array_agg(distinct x order by x), '{}') into v_new from unnest(p_panelists) u(x);
  if cardinality(v_new) > 20 then raise exception 'A panel can have at most 20 people.' using errcode = '23514'; end if;
  if v_iv.status not in ('REQUESTED','SCHEDULED','RESCHEDULED') then
    raise exception 'The panel can only be changed while the interview is requested, scheduled or rescheduled.' using errcode = '55000';
  end if;

  select coalesce(array_agg(p.auth_user_id order by p.auth_user_id), '{}') into v_old
    from ats.interview_panelist p where p.organization_id = v_org and p.interview_id = v_iv.id;
  if v_old = v_new then
    return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', true, 'panelists', to_jsonb(v_new));
  end if;

  delete from ats.interview_panelist p
   where p.organization_id = v_org and p.interview_id = v_iv.id and not (p.auth_user_id = any (v_new));
  insert into ats.interview_panelist (organization_id, interview_id, auth_user_id, added_by)
  select v_org, v_iv.id, x, v_uid from unnest(v_new) u(x)
  on conflict (organization_id, interview_id, auth_user_id) do nothing;
  update ats.interview set revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_iv.id
  returning * into v_iv;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'INTERVIEW', v_iv.id, 'INTERVIEW_PANEL_SET', v_uid, v_corr,
          jsonb_build_object('interview_id', v_iv.id, 'application_id', v_app_id,
                             'from_count', cardinality(v_old), 'to_count', cardinality(v_new)));
  return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false, 'panelists', to_jsonb(v_new));
end $$;

-- 3 fn_submit_scorecard (74's body + the "94" block; everything else byte-for-byte 74) -------------------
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

  -- 94: panel authorization. An interview with NO panelist rows behaves exactly as in 74 (any caller with
  -- ATS_INTERVIEW UPDATE may submit). Once a panel is set, only a panelist may. Placed after the replay/immutability and
  -- cancelled/no-show checks and before the insert, so nothing is written on refusal; the interview row is already locked
  -- FOR UPDATE, as is fn_set_interview_panel's, so the panel read here cannot change under this call.
  if exists (select 1 from ats.interview_panelist p where p.organization_id = v_org and p.interview_id = v_iv.id)
     and not exists (select 1 from ats.interview_panelist p
                      where p.organization_id = v_org and p.interview_id = v_iv.id and p.auth_user_id = v_uid) then
    raise exception 'Only a member of this interview''s panel can submit its scorecard.' using errcode = '42501', hint = 'ATS_NOT_ON_PANEL';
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

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_set_interview_panel(uuid,integer,uuid[])', 'ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;

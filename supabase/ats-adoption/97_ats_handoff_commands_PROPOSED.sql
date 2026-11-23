-- Druthion ATS handoff to Workforce (schema `ats`). Follows 96. APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp). Owner decisions 2026-11-16: a person opens New Employee
-- in Workforce from an ATS prefill; NO rate, pay, document or SSN crosses; ATS_HANDOFF APPROVE is the privilege.
--   fn_get_handoff_prefill(application)  READ  : candidate name (one string), start date, job title, handoff status. No rates.
--   fn_authorize_handoff(application, rev) APPROVE : stage OFFER + ACTIVE + an ACCEPTED offer -> stamps offer_accepted_at,
--       handoff_authorized_at/by. Creates nobody, moves no stage. Replay = no write.
--   fn_record_handoff(application, rev, employee) APPROVE : needs authorization; the employee must exist in the caller's
--       organization and not be linked elsewhere; sets application + candidate wfo_employee_id, moves the stage to
--       MOVED_TO_ONBOARDING with a stage_history row. Lock order: application, then candidate. No undo.
-- Audit CHECKs widened (strict superset of 96): entity APPLICATION; actions HANDOFF_AUTHORIZED, HANDOFF_RECORDED.
-- Two partial UNIQUE indexes: one employee can be claimed by one application / one candidate per organization.
begin;

create function pg_temp.ats97_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats97_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  v_et96 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_et97 text[] := array['APPLICATION'];
  v_ac96 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_ac97 text[] := array['HANDOFF_AUTHORIZED','HANDOFF_RECORDED'];
  v_cur_et text; v_cur_ac text;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.candidate_application') is null or to_regclass('ats.candidate') is null
     or to_regclass('ats.offer') is null or to_regclass('ats.stage_history') is null or to_regclass('wfo.wfo_employee') is null then
    raise exception 'ATS97_PRECONDITION: an ats table or wfo.wfo_employee is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null then
    raise exception 'ATS97_PRECONDITION: ats.fn_guard_79 (79) is missing. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if (v_cur_et is distinct from pg_temp.ats97_check_text('entity_type', v_et96) and v_cur_et is distinct from pg_temp.ats97_check_text('entity_type', v_et96 || v_et97))
     or (v_cur_ac is distinct from pg_temp.ats97_check_text('action', v_ac96) and v_cur_ac is distinct from pg_temp.ats97_check_text('action', v_ac96 || v_ac97)) then
    raise exception 'ATS97_PRECONDITION: the audit CHECKs are neither the 96 nor the 97 definition (apply 96 first). Nothing was changed.' using errcode = '55000';
  end if;
  if v_cur_et = pg_temp.ats97_check_text('entity_type', v_et96) then
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))', pg_temp.ats97_array_sql(v_et96 || v_et97));
  end if;
  if v_cur_ac = pg_temp.ats97_check_text('action', v_ac96) then
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))', pg_temp.ats97_array_sql(v_ac96 || v_ac97));
  end if;
end $pre$;

create unique index if not exists candidate_application_wfo_employee_uidx on ats.candidate_application (organization_id, wfo_employee_id) where wfo_employee_id is not null;
create unique index if not exists candidate_wfo_employee_uidx on ats.candidate (organization_id, wfo_employee_id) where wfo_employee_id is not null;

create or replace function ats.fn_get_handoff_prefill(p_application_id uuid)
returns jsonb language plpgsql stable security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_HANDOFF'], 'READ');
  v_app ats.candidate_application%rowtype;
  v_name text; v_title text; v_start date;
begin
  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
  select c.full_name into v_name from ats.candidate c where c.organization_id = v_org and c.id = v_app.candidate_id;
  select o.title into v_title from ats.job_opening o where o.organization_id = v_org and o.id = v_app.opening_id;
  select f.start_date into v_start from ats.offer f
   where f.organization_id = v_org and f.application_id = v_app.id and f.status = 'ACCEPTED' order by f.version_no desc limit 1;
  return jsonb_build_object('application_id', v_app.id, 'candidate_name', v_name, 'job_title', v_title, 'start_date', v_start,
                            'current_stage', v_app.current_stage, 'status', v_app.status, 'revision', v_app.revision,
                            'offer_accepted_at', v_app.offer_accepted_at, 'handoff_authorized_at', v_app.handoff_authorized_at,
                            'wfo_employee_id', v_app.wfo_employee_id);
end $$;

create or replace function ats.fn_authorize_handoff(p_application_id uuid, p_expected_revision integer)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_HANDOFF'], 'APPROVE');
  v_uid uuid := auth.uid();
  v_app ats.candidate_application%rowtype;
  v_accepted timestamptz;
  v_corr uuid := gen_random_uuid();
begin
  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
  if v_app.handoff_authorized_at is not null then
    return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;
  if p_expected_revision is distinct from v_app.revision then
    raise exception 'Application was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if v_app.status <> 'ACTIVE' or v_app.current_stage <> 'OFFER' then
    raise exception 'A handoff can only be authorized for an active application at the offer stage.' using errcode = '55000';
  end if;
  select f.accepted_at into v_accepted from ats.offer f
   where f.organization_id = v_org and f.application_id = v_app.id and f.status = 'ACCEPTED' order by f.version_no desc limit 1;
  if v_accepted is null then
    raise exception 'An accepted offer is required before a handoff.' using errcode = '55000';
  end if;

  update ats.candidate_application
     set offer_accepted_at = v_accepted, handoff_authorized_at = now(), handoff_authorized_by = v_uid, revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_app.id
  returning * into v_app;
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'APPLICATION', v_app.id, 'HANDOFF_AUTHORIZED', v_uid, v_corr,
          jsonb_build_object('application_id', v_app.id, 'candidate_id', v_app.candidate_id, 'opening_id', v_app.opening_id));
  return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

create or replace function ats.fn_record_handoff(p_application_id uuid, p_expected_revision integer, p_employee_id uuid)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_HANDOFF'], 'APPROVE');
  v_uid uuid := auth.uid();
  v_app ats.candidate_application%rowtype;
  v_cand ats.candidate%rowtype;
  v_from text;
  v_corr uuid := gen_random_uuid();
begin
  select * into v_app from ats.candidate_application where organization_id = v_org and id = p_application_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
  select * into v_cand from ats.candidate where organization_id = v_org and id = v_app.candidate_id for update;
  if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;

  if p_employee_id is not null and v_app.wfo_employee_id = p_employee_id and v_app.current_stage = 'MOVED_TO_ONBOARDING' then
    return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', true);
  end if;
  if p_expected_revision is distinct from v_app.revision then
    raise exception 'Application was changed by someone else; reload and try again.' using errcode = '40001';
  end if;
  if p_employee_id is null then raise exception 'An employee is required.' using errcode = '23514'; end if;
  if v_app.handoff_authorized_at is null then
    raise exception 'The handoff must be authorized first.' using errcode = '55000';
  end if;
  if v_app.wfo_employee_id is not null or v_app.current_stage = 'MOVED_TO_ONBOARDING' then
    raise exception 'This application is already linked to an employee.' using errcode = '55000';
  end if;
  if not exists (select 1 from wfo.wfo_employee e where e.organization_id = v_org and e.employee_id = p_employee_id) then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if exists (select 1 from ats.candidate_application a where a.organization_id = v_org and a.wfo_employee_id = p_employee_id)
     or exists (select 1 from ats.candidate c where c.organization_id = v_org and c.wfo_employee_id = p_employee_id) then
    raise exception 'This employee is already linked to another application or candidate.' using errcode = '55000';
  end if;

  v_from := v_app.current_stage;
  update ats.candidate_application
     set wfo_employee_id = p_employee_id, current_stage = 'MOVED_TO_ONBOARDING', stage_entered_at = now(), revision = revision + 1, updated_at = now()
   where organization_id = v_org and id = v_app.id
  returning * into v_app;
  update ats.candidate set wfo_employee_id = p_employee_id where organization_id = v_org and id = v_cand.id;
  insert into ats.stage_history (organization_id, application_id, from_stage, to_stage, reason, actor_auth_user_id, correlation_id)
  values (v_org, v_app.id, v_from, 'MOVED_TO_ONBOARDING', 'Handed off to Workforce', v_uid, v_corr);
  insert into ats.audit_event (organization_id, entity_type, entity_id, action, actor_auth_user_id, correlation_id, detail)
  values (v_org, 'APPLICATION', v_app.id, 'HANDOFF_RECORDED', v_uid, v_corr,
          jsonb_build_object('application_id', v_app.id, 'candidate_id', v_app.candidate_id, 'employee_id', p_employee_id,
                             'from_stage', v_from, 'to_stage', 'MOVED_TO_ONBOARDING'));
  return jsonb_build_object('entity', to_jsonb(v_app), 'revision', v_app.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;

do $own$
declare s text;
begin
  foreach s in array array['ats.fn_get_handoff_prefill(uuid)', 'ats.fn_authorize_handoff(uuid,integer)', 'ats.fn_record_handoff(uuid,integer,uuid)'] loop
    execute format('alter function %s owner to postgres', s);
    execute format('revoke all on function %s from public, anon', s);
    execute format('grant execute on function %s to authenticated', s);
  end loop;
end $own$;

commit;

-- Druthion ATS interviews that do not need a submission (schema `ats`). Follows 102. PROPOSED: NOT applied to any project. Apply only with the owner's separate approval, never with `supabase db push`.
--
-- WHY. ats.interview.application_id was NOT NULL, so an interview could only be scheduled for a candidate who was already shortlisted, RTR'd and SUBMITTED. A recruiter's first screening
--   call comes before any of that. Owner decision 2026-11-17: only the CANDIDATE is mandatory; requirement and submission are optional links.
--
-- WHAT.
--   interview.application_id becomes NULLABLE. New columns: candidate_id (NOT NULL; backfilled from the application), opening_id (optional), submission_id (optional; needs an application),
--   interview_type SCREENING | TECHNICAL | MANAGERIAL | CLIENT | FINAL (NULL on interviews created before 103). A trigger fills candidate_id / opening_id from the application whenever
--   an application is set, so fn_schedule_interview (73) keeps working unchanged and an interview can never contradict its application.
--   ats.fn_schedule_candidate_interview(...): the new command. ATS_INTERVIEW CREATE. Candidate must be ACTIVE in this organization; an opening must exist in it; a submission must belong to the
--   candidate (it then supplies the application and the opening). Refuses a candidate double-booking (overlap with another live interview of the same candidate). Same round + same details = replay.
--   No stage rule: scheduling does not require SUBMITTED / INTERVIEW and never moves an application.
--   The four commands that lock "application, then interview" (fn_complete_interview, fn_cancel_interview, fn_reschedule_interview, fn_set_interview_panel) now skip the application lock when
--   there is none (asserted text edits: each needle must occur exactly once). Their other rules are unchanged. Scorecards, assessments, responses and evidence never needed an application.
begin;

create function pg_temp.ats103_patch(p_sig text, p_old text, p_new text) returns void language plpgsql as $$
declare v_def text; v_n integer;
begin
  v_def := pg_get_functiondef(p_sig::regprocedure);
  v_n := (length(v_def) - length(replace(v_def, p_old, ''))) / length(p_old);
  if v_n <> 1 then raise exception 'ATS103_PRECONDITION: % has % occurrence(s) of the text to change, expected 1. Nothing was changed.', p_sig, v_n using errcode = '55000'; end if;
  execute replace(v_def, p_old, p_new);
end $$;

do $pre$
begin
  if to_regclass('ats.interview') is null or to_regclass('ats.candidate') is null or to_regclass('ats.job_opening') is null or to_regclass('ats.submission') is null
     or to_regprocedure('ats.fn_guard_79(text[],text)') is null or to_regprocedure('ats.fn_complete_interview(uuid,integer,text)') is null
     or to_regprocedure('ats.fn_cancel_interview(uuid,integer,text)') is null or to_regprocedure('ats.fn_set_interview_panel(uuid,integer,uuid[])') is null
     or to_regprocedure('ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)') is null then
    raise exception 'ATS103_PRECONDITION: an ats table or interview command is missing (apply 73-99 first). Nothing was changed.' using errcode = '55000';
  end if;
  if exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'candidate_id' and not attisdropped) then
    raise exception 'ATS103_PRECONDITION: ats.interview.candidate_id already exists (103 is already applied). Nothing was changed.' using errcode = '55000';
  end if;
end $pre$;

alter table ats.interview alter column application_id drop not null;
alter table ats.interview add column candidate_id uuid, add column opening_id uuid, add column submission_id uuid, add column interview_type text;
update ats.interview i set candidate_id = a.candidate_id, opening_id = a.opening_id
  from ats.candidate_application a where a.organization_id = i.organization_id and a.id = i.application_id;
alter table ats.interview alter column candidate_id set not null;
alter table ats.interview add constraint interview_type_check check (interview_type is null or interview_type in ('SCREENING','TECHNICAL','MANAGERIAL','CLIENT','FINAL'));
alter table ats.interview add constraint interview_submission_needs_application_check check (submission_id is null or application_id is not null);
alter table ats.interview add constraint interview_candidate_fk foreign key (organization_id, candidate_id) references ats.candidate (organization_id, id);
alter table ats.interview add constraint interview_opening_fk foreign key (organization_id, opening_id) references ats.job_opening (organization_id, id);
alter table ats.interview add constraint interview_submission_fk foreign key (organization_id, submission_id) references ats.submission (organization_id, id);
create index interview_candidate_idx on ats.interview (organization_id, candidate_id, starts_at);

create function ats.tg_interview_links() returns trigger language plpgsql security definer set search_path = ats, pg_temp as $$
declare a ats.candidate_application%rowtype;
begin
  if new.application_id is not null then
    select * into a from ats.candidate_application where organization_id = new.organization_id and id = new.application_id;
    if not found then raise exception 'Application not found.' using errcode = 'P0002'; end if;
    new.candidate_id := a.candidate_id;
    new.opening_id := a.opening_id;
  end if;
  return new;
end $$;
revoke all on function ats.tg_interview_links() from public, anon, authenticated;
create trigger interview_links before insert or update on ats.interview for each row execute function ats.tg_interview_links();

-- the four commands that locked the application first ---------------------------------------------------------------
select pg_temp.ats103_patch('ats.fn_complete_interview(uuid,integer,text)',
  'select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;',
  'if v_app_id is not null then select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;');
select pg_temp.ats103_patch('ats.fn_complete_interview(uuid,integer,text)', 'and application_id = v_app_id for update;', 'and application_id is not distinct from v_app_id for update;');
select pg_temp.ats103_patch('ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)',
  'select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update;',
  'if v_app_id is not null then select * into v_app from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;');
select pg_temp.ats103_patch('ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text)', 'and application_id = v_app_id for update;', 'and application_id is not distinct from v_app_id for update;');
select pg_temp.ats103_patch('ats.fn_cancel_interview(uuid,integer,text)',
  'perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update;',
  'if v_app_id is not null then perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;');
select pg_temp.ats103_patch('ats.fn_cancel_interview(uuid,integer,text)', 'and application_id = v_app_id for update;', 'and application_id is not distinct from v_app_id for update;');
select pg_temp.ats103_patch('ats.fn_set_interview_panel(uuid,integer,uuid[])',
  'perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update;',
  'if v_app_id is not null then perform 1 from ats.candidate_application where organization_id = v_org and id = v_app_id for update; end if;');
select pg_temp.ats103_patch('ats.fn_set_interview_panel(uuid,integer,uuid[])', 'and application_id = v_app_id for update;', 'and application_id is not distinct from v_app_id for update;');

-- the new command ---------------------------------------------------------------------------------------------------
create function ats.fn_schedule_candidate_interview(p_candidate_id uuid, p_interview_type text, p_round_label text, p_mode text, p_starts_at timestamptz, p_ends_at timestamptz,
  p_timezone text, p_location_or_link text, p_panel jsonb default '[]'::jsonb, p_opening_id uuid default null, p_submission_id uuid default null)
returns jsonb language plpgsql security definer set search_path = ats, pg_temp as $$
declare
  v_org bigint := ats.fn_guard_79(array['ATS_INTERVIEW'], 'CREATE');
  v_uid uuid := auth.uid();
  v_cand ats.candidate%rowtype;
  v_sub ats.submission%rowtype;
  v_app ats.candidate_application%rowtype;
  v_app_id uuid;
  v_open uuid := p_opening_id;
  v_iv ats.interview%rowtype;
  v_round text := btrim(coalesce(p_round_label, ''));
  v_link text := nullif(btrim(coalesce(p_location_or_link, '')), '');
  v_corr uuid := gen_random_uuid();
begin
  if p_candidate_id is null then raise exception 'A candidate is required.' using errcode = '23514'; end if;
  if p_interview_type is null or p_interview_type not in ('SCREENING','TECHNICAL','MANAGERIAL','CLIENT','FINAL') then
    raise exception 'Unknown interview type.' using errcode = '23514';
  end if;
  if v_round = '' or char_length(v_round) > 80 then raise exception 'A round name of 1 to 80 characters is required.' using errcode = '23514'; end if;
  if p_mode is null or p_mode not in ('PHONE','VIDEO','ONSITE') then raise exception 'Unknown interview mode.' using errcode = '23514'; end if;
  if p_starts_at is null or p_ends_at is null or p_starts_at >= p_ends_at then raise exception 'Interview must end after it starts.' using errcode = '23514'; end if;
  if p_timezone is null or not exists (select 1 from pg_catalog.pg_timezone_names where name = p_timezone) then raise exception 'Unknown time zone.' using errcode = '23514'; end if;
  if p_panel is null or jsonb_typeof(p_panel) <> 'array' then raise exception 'Panel must be a JSON array.' using errcode = '23514'; end if;

  select * into v_cand from ats.candidate where organization_id = v_org and id = p_candidate_id;
  if not found then raise exception 'Candidate not found.' using errcode = 'P0002'; end if;
  if v_cand.status <> 'ACTIVE' then raise exception 'Candidate is not active.' using errcode = '55000'; end if;
  perform pg_advisory_xact_lock(hashtextextended('ats.candidate_interview:' || v_org::text || ':' || p_candidate_id::text, 0));

  if p_submission_id is not null then
    select * into v_sub from ats.submission where organization_id = v_org and id = p_submission_id;
    if not found then raise exception 'Submission not found.' using errcode = 'P0002'; end if;
    select * into v_app from ats.candidate_application where organization_id = v_org and id = v_sub.application_id;
    if v_app.candidate_id is distinct from p_candidate_id then raise exception 'That submission belongs to another candidate.' using errcode = '23514'; end if;
    if v_open is not null and v_open <> v_app.opening_id then raise exception 'That submission is for a different requirement.' using errcode = '23514'; end if;
    v_app_id := v_app.id; v_open := v_app.opening_id;
  elsif v_open is not null and not exists (select 1 from ats.job_opening where organization_id = v_org and id = v_open) then
    raise exception 'Requirement not found.' using errcode = 'P0002';
  end if;

  -- same candidate + round + link target: identical details are a replay, anything else is refused
  select * into v_iv from ats.interview
   where organization_id = v_org and candidate_id = p_candidate_id and round_label = v_round and status <> 'CANCELLED'
     and application_id is not distinct from v_app_id and opening_id is not distinct from v_open
   order by created_at limit 1;
  if found then
    if v_iv.starts_at = p_starts_at and v_iv.ends_at = p_ends_at and v_iv.mode is not distinct from p_mode and v_iv.timezone = p_timezone
       and v_iv.location_or_link is not distinct from v_link and v_iv.panel_json is not distinct from p_panel and v_iv.interview_type is not distinct from p_interview_type then
      return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', true);
    end if;
    raise exception 'ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED: this round already has a scheduled interview with different details.'
      using errcode = '55000', hint = 'ATS_INTERVIEW_ROUND_ALREADY_SCHEDULED';
  end if;
  if exists (select 1 from ats.interview where organization_id = v_org and candidate_id = p_candidate_id and status in ('REQUESTED','SCHEDULED','RESCHEDULED')
               and starts_at < p_ends_at and ends_at > p_starts_at) then
    raise exception 'ATS_INTERVIEW_CONFLICT: this candidate already has an interview at that time.' using errcode = '55000', hint = 'ATS_INTERVIEW_CONFLICT';
  end if;

  insert into ats.interview (organization_id, application_id, candidate_id, opening_id, submission_id, interview_type, round_label, mode, starts_at, ends_at, timezone, location_or_link, panel_json, status, created_by)
  values (v_org, v_app_id, p_candidate_id, v_open, p_submission_id, p_interview_type, v_round, p_mode, p_starts_at, p_ends_at, p_timezone, v_link, p_panel, 'SCHEDULED', v_uid)
  returning * into v_iv;
  return jsonb_build_object('entity', to_jsonb(v_iv), 'revision', v_iv.revision, 'correlation_id', v_corr, 'replayed', false);
end $$;
alter function ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid) owner to postgres;
revoke all on function ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid) from public, anon;
grant execute on function ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid) to authenticated;

commit;
notify pgrst, 'reload schema';

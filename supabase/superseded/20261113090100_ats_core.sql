-- SUPERSEDED by 20261113224424_ats_core_schema. Do not run (20261113090100 references admin.app_user, which no longer exists; the registration file must be rewritten per ATS_NEXT_STEPS_FOR_CLAUDE_CODE.md section 2).
-- PROPOSED / UNAPPLIED. Dedicated ats schema; server authorization must be reconciled with live helpers.
begin;
create schema if not exists ats;
create type ats.stage_code as enum ('SHORTLISTED','RTR_DONE','SUBMITTED','INTERVIEW','OFFER','MOVED_TO_ONBOARDING');
create table ats.job_opening(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id), opening_code text not null,
 title text not null, client_name text not null, status text not null check(status in('DRAFT','OPEN','ON_HOLD','FILLED','CLOSED','CANCELLED')),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(), unique(organization_id,opening_code));
create table ats.candidate(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id), candidate_number text not null,
 full_name text not null, email_normalized text, status text not null default 'ACTIVE' check(status in('ACTIVE','ARCHIVED','ANONYMIZED')),
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(), unique(organization_id,candidate_number));
create table ats.candidate_application(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id), candidate_id uuid not null references ats.candidate(id),
 opening_id uuid not null references ats.job_opening(id), current_stage ats.stage_code not null default 'SHORTLISTED', revision integer not null default 1,
 offer_accepted_at timestamptz, handoff_authorized_at timestamptz, handoff_authorized_by bigint references admin.app_user(user_id), wfo_employee_id uuid,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now(), unique(candidate_id,opening_id));
create table ats.stage_history(
 id bigint generated always as identity primary key, organization_id bigint not null references admin.organization(organization_id), application_id uuid not null references ats.candidate_application(id),
 from_stage ats.stage_code, to_stage ats.stage_code not null, reason text, actor_user_id bigint not null references admin.app_user(user_id), correlation_id uuid not null default gen_random_uuid(), created_at timestamptz not null default now());
create table ats.interview(id uuid primary key default gen_random_uuid(),organization_id bigint not null references admin.organization(organization_id),application_id uuid not null references ats.candidate_application(id),starts_at timestamptz not null,ends_at timestamptz not null,status text not null check(status in('SCHEDULED','COMPLETED','CANCELLED','NO_SHOW')),check(starts_at<ends_at));
create table ats.interview_question(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id),
 role_family text not null, question_type text not null check(question_type in('PHONE_SCREEN','AUTHENTICITY','DEPTH_PROBE','TECHNICAL','BEHAVIORAL')),
 prompt text not null, probe_json jsonb not null default '[]', rubric_json jsonb not null default '{}', display_order integer not null default 10,
 is_active boolean not null default true, created_at timestamptz not null default now());
create table ats.interview_screening_evidence(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id),
 interview_id uuid not null references ats.interview(id), evidence_type text not null check(evidence_type in('IDENTITY','LINKEDIN_RESUME','ENVIRONMENT','EMPLOYMENT_TIMELINE','DEPTH_PROBE')),
 status text not null check(status in('NOT_STARTED','VERIFIED','MISMATCH','CONCERN','CLEARED')), notes text,
 recorded_by bigint not null references admin.app_user(user_id), recorded_at timestamptz not null default now(), unique(interview_id,evidence_type));
create table ats.interview_assessment(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id),
 interview_id uuid not null references ats.interview(id), assessment_type text not null check(assessment_type in('QUESTION_SET','LIVE_CODING','TAKE_HOME','DEBUGGING')),
 title text not null, instructions text not null, time_limit_minutes integer check(time_limit_minutes between 5 and 240), status text not null default 'DRAFT' check(status in('DRAFT','ASSIGNED','IN_PROGRESS','SUBMITTED','REVIEWED','CANCELLED')),
 revision integer not null default 1, created_by bigint not null references admin.app_user(user_id), created_at timestamptz not null default now());
create table ats.interview_response(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id), interview_id uuid not null references ats.interview(id),
 question_id uuid references ats.interview_question(id), assessment_id uuid references ats.interview_assessment(id), response_notes text,
 rating numeric(2,1) check(rating between 0 and 5), evidence_json jsonb not null default '{}', recorded_by bigint not null references admin.app_user(user_id), recorded_at timestamptz not null default now(),
 check(question_id is not null or assessment_id is not null));
create table ats.interview_scorecard(
 id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id), interview_id uuid not null references ats.interview(id),
 interviewer_user_id bigint not null references admin.app_user(user_id), identity_score numeric(2,1) check(identity_score between 0 and 5), depth_score numeric(2,1) check(depth_score between 0 and 5),
 communication_score numeric(2,1) check(communication_score between 0 and 5), technical_score numeric(2,1) check(technical_score between 0 and 5),
 recommendation text not null check(recommendation in('ADVANCE','HOLD','REJECT')), decision_evidence text not null, submitted_at timestamptz,
 created_at timestamptz not null default now(), unique(interview_id,interviewer_user_id));
create table ats.offer(id uuid primary key default gen_random_uuid(),organization_id bigint not null references admin.organization(organization_id),application_id uuid not null references ats.candidate_application(id),status text not null check(status in('DRAFT','PENDING_APPROVAL','APPROVED','REJECTED','SENT','ACCEPTED','DECLINED','WITHDRAWN','EXPIRED')),accepted_at timestamptz,created_at timestamptz not null default now());
create index on ats.candidate_application(organization_id,current_stage); create index on ats.job_opening(organization_id,status); create index on ats.candidate(organization_id,status);

alter table ats.job_opening enable row level security; alter table ats.job_opening force row level security;
alter table ats.candidate enable row level security; alter table ats.candidate force row level security;
alter table ats.candidate_application enable row level security; alter table ats.candidate_application force row level security;
alter table ats.stage_history enable row level security; alter table ats.stage_history force row level security;
alter table ats.interview enable row level security; alter table ats.interview force row level security;
alter table ats.interview_question enable row level security; alter table ats.interview_question force row level security;
alter table ats.interview_screening_evidence enable row level security; alter table ats.interview_screening_evidence force row level security;
alter table ats.interview_assessment enable row level security; alter table ats.interview_assessment force row level security;
alter table ats.interview_response enable row level security; alter table ats.interview_response force row level security;
alter table ats.interview_scorecard enable row level security; alter table ats.interview_scorecard force row level security;
alter table ats.offer enable row level security; alter table ats.offer force row level security;
revoke all on schema ats from public,anon; revoke all on all tables in schema ats from public,anon,authenticated;

-- Intentionally fail closed until the live helper signatures are verified. Replace this policy template
-- with active-organization + interface/action checks in a reviewed integration migration.
create policy ats_job_opening_deny on ats.job_opening as restrictive for all to authenticated using(false) with check(false);
create policy ats_candidate_deny on ats.candidate as restrictive for all to authenticated using(false) with check(false);
create policy ats_application_deny on ats.candidate_application as restrictive for all to authenticated using(false) with check(false);
create policy ats_history_deny on ats.stage_history as restrictive for all to authenticated using(false) with check(false);
create policy ats_interview_deny on ats.interview as restrictive for all to authenticated using(false) with check(false);
create policy ats_interview_question_deny on ats.interview_question as restrictive for all to authenticated using(false) with check(false);
create policy ats_interview_evidence_deny on ats.interview_screening_evidence as restrictive for all to authenticated using(false) with check(false);
create policy ats_interview_assessment_deny on ats.interview_assessment as restrictive for all to authenticated using(false) with check(false);
create policy ats_interview_response_deny on ats.interview_response as restrictive for all to authenticated using(false) with check(false);
create policy ats_interview_scorecard_deny on ats.interview_scorecard as restrictive for all to authenticated using(false) with check(false);
create policy ats_offer_deny on ats.offer as restrictive for all to authenticated using(false) with check(false);
commit;
notify pgrst,'reload schema';

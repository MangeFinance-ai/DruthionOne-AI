-- Druthion ATS core schema (schema `ats`). Additive only: touches no wfo/mfin/admin object.
-- Access model = live platform pattern (verified 2026-11-13 against project ftvphmlllttgtpmmgzvp):
--   restrictive: organization_id = admin.fn_caller_organization_id()
--   restrictive: admin.fn_session_must_change_password() is not true
--   permissive : admin.fn_has_interface_privilege_in_org(org, ATS_* interface codes, action)
-- Until the ATS interfaces are registered and granted, every policy evaluates false (fail closed).
-- Governed records (stage, RTR, submission, scorecard, offer, quota, SLA) are read-only to clients;
-- writes arrive through security-definer commands in a later migration.
-- Actor columns hold auth.users ids without a foreign key, so audit rows never block user removal.

create schema if not exists ats;
revoke all on schema ats from public, anon;
grant usage on schema ats to authenticated, service_role;

create sequence ats.opening_code_seq start 3000;
create sequence ats.candidate_number_seq start 1000;
create sequence ats.submission_number_seq start 400;

create function ats.fn_can(p_interface_codes text[], p_privilege_code text)
returns boolean language sql stable set search_path = '' as $$
  select admin.fn_has_interface_privilege_in_org(admin.fn_caller_organization_id(), p_interface_codes, p_privilege_code);
$$;

create function ats.tg_touch_row() returns trigger language plpgsql set search_path = '' as $$
begin
  new.updated_at := now();
  if tg_op = 'UPDATE' then
    new.organization_id := old.organization_id;
    new.created_at := old.created_at;
    new.revision := old.revision + 1;
  end if;
  return new;
end $$;

-- ---------- masters ----------
create table ats.job_opening (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  opening_code text not null default ('REQ-' || nextval('ats.opening_code_seq')),
  title text not null check (btrim(title) <> ''),
  opening_type text not null default 'VENDOR' check (opening_type in ('INTERNAL','CLIENT','VENDOR')),
  client_name text not null,
  customer_id uuid references mfin.customer(id),
  vendor_id uuid references mfin.vendor(id),
  vendor_requisition_ref text,
  employment_type text check (employment_type in ('CONTRACT','CONTRACT_TO_HIRE','PERMANENT')),
  location text,
  work_mode text check (work_mode in ('ONSITE','HYBRID','REMOTE')),
  positions integer not null default 1 check (positions > 0),
  bill_rate numeric(10,2) check (bill_rate >= 0),
  pay_rate_max numeric(10,2) check (pay_rate_max >= 0),
  rate_unit text not null default 'HOUR' check (rate_unit in ('HOUR','DAY','MONTH','YEAR')),
  currency_code text not null default 'USD' check (currency_code ~ '^[A-Z]{3}$'),
  submission_deadline date,
  required_skills text[] not null default '{}',
  description text,
  recruiter_auth_user_id uuid,
  status text not null default 'DRAFT' check (status in ('DRAFT','OPEN','ON_HOLD','FILLED','CLOSED','CANCELLED')),
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, opening_code),
  unique (organization_id, id)
);
create index job_opening_org_status_idx on ats.job_opening (organization_id, status);
create index job_opening_vendor_idx on ats.job_opening (vendor_id) where vendor_id is not null;
create index job_opening_customer_idx on ats.job_opening (customer_id) where customer_id is not null;

create table ats.candidate (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  candidate_number text not null default ('CAN-' || nextval('ats.candidate_number_seq')),
  full_name text not null check (btrim(full_name) <> ''),
  email_normalized text check (email_normalized = lower(btrim(email_normalized))),
  phone text,
  city text, state_code text, postal_code text,
  current_title text,
  work_authorization text check (work_authorization in ('US_CITIZEN','GREEN_CARD','GC_EAD','H1B','H4_EAD','L2_EAD','OPT','STEM_OPT','TN','OTHER')),
  linkedin_url text,
  relevant_experience_years numeric(4,1) check (relevant_experience_years >= 0),
  us_experience_years numeric(4,1) check (us_experience_years >= 0),
  available_from date,
  expected_rate numeric(10,2) check (expected_rate >= 0),
  rate_unit text not null default 'HOUR' check (rate_unit in ('HOUR','DAY','MONTH','YEAR')),
  open_to_relocation boolean,
  skills text[] not null default '{}',
  source text,
  wfo_employee_id uuid references wfo.wfo_employee(employee_id),
  owner_auth_user_id uuid,
  status text not null default 'ACTIVE' check (status in ('ACTIVE','ARCHIVED','ANONYMIZED')),
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, candidate_number),
  unique (organization_id, id)
);
create unique index candidate_org_email_uidx on ats.candidate (organization_id, email_normalized) where email_normalized is not null and status <> 'ANONYMIZED';
create index candidate_org_status_idx on ats.candidate (organization_id, status);
create index candidate_skills_gin on ats.candidate using gin (skills);
create index candidate_wfo_employee_idx on ats.candidate (wfo_employee_id) where wfo_employee_id is not null;

create table ats.candidate_document (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  candidate_id uuid not null,
  doc_type text not null check (doc_type in ('RESUME','PHOTO_ID','WORK_AUTHORIZATION','I94','H1B_APPROVAL','PASSPORT','REFERENCE','OTHER')),
  storage_path text not null,
  file_sha256 text,
  expires_on date,
  verified_at timestamptz,
  verified_by uuid,
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  foreign key (organization_id, candidate_id) references ats.candidate (organization_id, id)
);
create index candidate_document_candidate_idx on ats.candidate_document (organization_id, candidate_id);

create table ats.vendor_contact (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  vendor_id uuid not null references mfin.vendor(id),
  full_name text not null,
  role_title text,
  email text,
  phone text,
  is_primary boolean not null default false,
  status text not null default 'ACTIVE' check (status in ('ACTIVE','INACTIVE')),
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now()
);
create index vendor_contact_vendor_idx on ats.vendor_contact (organization_id, vendor_id);
create unique index vendor_contact_primary_uidx on ats.vendor_contact (organization_id, vendor_id) where is_primary and status = 'ACTIVE';

create table ats.setup_step (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  step_code text not null,
  completed_at timestamptz,
  completed_by uuid,
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (organization_id, step_code)
);

-- ---------- pipeline ----------
create table ats.candidate_application (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  candidate_id uuid not null,
  opening_id uuid not null,
  current_stage text not null default 'SHORTLISTED' check (current_stage in ('SHORTLISTED','RTR_DONE','SUBMITTED','INTERVIEW','OFFER','MOVED_TO_ONBOARDING')),
  status text not null default 'ACTIVE' check (status in ('ACTIVE','ON_HOLD','REJECTED','WITHDRAWN')),
  close_reason text,
  stage_entered_at timestamptz not null default now(),
  offer_accepted_at timestamptz,
  handoff_authorized_at timestamptz,
  handoff_authorized_by uuid,
  wfo_employee_id uuid references wfo.wfo_employee(employee_id),
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, candidate_id, opening_id),
  unique (organization_id, id),
  foreign key (organization_id, candidate_id) references ats.candidate (organization_id, id),
  foreign key (organization_id, opening_id) references ats.job_opening (organization_id, id),
  check (handoff_authorized_at is null or offer_accepted_at is not null),
  check (wfo_employee_id is null or handoff_authorized_at is not null)
);
create index candidate_application_stage_idx on ats.candidate_application (organization_id, current_stage) where status = 'ACTIVE';
create index candidate_application_opening_idx on ats.candidate_application (organization_id, opening_id);
create index candidate_application_wfo_employee_idx on ats.candidate_application (wfo_employee_id) where wfo_employee_id is not null;

create table ats.stage_history (
  id bigint generated always as identity primary key,
  organization_id bigint not null,
  application_id uuid not null,
  from_stage text,
  to_stage text not null,
  reason text,
  actor_auth_user_id uuid not null,
  correlation_id uuid not null default gen_random_uuid(),
  created_at timestamptz not null default now(),
  foreign key (organization_id, application_id) references ats.candidate_application (organization_id, id)
);
create index stage_history_application_idx on ats.stage_history (organization_id, application_id, created_at desc);

create table ats.rtr_authorization (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  application_id uuid not null,
  consent_version text not null,
  consent_text_sha256 text not null,
  signer_legal_name text not null,
  signature_method text not null check (signature_method in ('TYPED_NAME','DOCUSIGN','ADOBE_SIGN','UPLOADED_COPY')),
  signed_at timestamptz not null,
  valid_until date,
  signing_ip_hash text,
  evidence_sha256 text not null,
  evidence_storage_path text,
  provider_envelope_id text,
  revoked_at timestamptz,
  revoked_reason text,
  correlation_id uuid not null,
  recorded_by uuid not null,
  created_at timestamptz not null default now(),
  unique (organization_id, application_id, consent_version),
  unique (organization_id, id),
  foreign key (organization_id, application_id) references ats.candidate_application (organization_id, id)
);

create table ats.submission (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  application_id uuid not null,
  submission_number text not null default ('SUB-' || nextval('ats.submission_number_seq')),
  vendor_id uuid references mfin.vendor(id),
  recipient_contact_id uuid references ats.vendor_contact(id),
  recipient_name text,
  recipient_email text,
  bill_rate numeric(10,2) check (bill_rate >= 0),
  pay_rate numeric(10,2) check (pay_rate >= 0),
  rtr_authorization_id uuid,
  status text not null default 'DRAFT' check (status in ('DRAFT','READY','SENT','ACKNOWLEDGED','VENDOR_REVIEW','CLIENT_SUBMITTED','INTERVIEW','OFFER','REJECTED','WITHDRAWN')),
  payload_snapshot jsonb,
  sent_at timestamptz,
  sent_by uuid,
  idempotency_key uuid,
  response_due_at timestamptz,
  vendor_submitted_to text,
  vendor_submitted_at timestamptz,
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, submission_number),
  unique (organization_id, id),
  unique (organization_id, idempotency_key),
  foreign key (organization_id, application_id) references ats.candidate_application (organization_id, id),
  foreign key (organization_id, rtr_authorization_id) references ats.rtr_authorization (organization_id, id),
  check ((status in ('DRAFT','READY')) = (sent_at is null) or status in ('REJECTED','WITHDRAWN'))
);
create unique index submission_one_live_per_application_uidx on ats.submission (organization_id, application_id) where status not in ('REJECTED','WITHDRAWN');
create index submission_org_status_idx on ats.submission (organization_id, status);
create index submission_vendor_idx on ats.submission (vendor_id) where vendor_id is not null;
create index submission_recipient_contact_idx on ats.submission (recipient_contact_id) where recipient_contact_id is not null;
create index submission_rtr_idx on ats.submission (organization_id, rtr_authorization_id) where rtr_authorization_id is not null;

create table ats.submission_event (
  id bigint generated always as identity primary key,
  organization_id bigint not null,
  submission_id uuid not null,
  from_status text,
  to_status text not null,
  actor_kind text not null check (actor_kind in ('RECRUITER','VENDOR','CANDIDATE','SYSTEM')),
  actor_auth_user_id uuid,
  note text,
  correlation_id uuid not null default gen_random_uuid(),
  created_at timestamptz not null default now(),
  foreign key (organization_id, submission_id) references ats.submission (organization_id, id)
);
create index submission_event_submission_idx on ats.submission_event (organization_id, submission_id, created_at desc);

-- ---------- interviews ----------
create table ats.interview (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  application_id uuid not null,
  round_label text not null default 'Round 1',
  mode text check (mode in ('PHONE','VIDEO','ONSITE')),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  timezone text not null default 'America/Phoenix',
  location_or_link text,
  panel_json jsonb not null default '[]',
  status text not null default 'SCHEDULED' check (status in ('REQUESTED','SCHEDULED','COMPLETED','FEEDBACK_DUE','RESCHEDULED','CANCELLED','NO_SHOW')),
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, id),
  foreign key (organization_id, application_id) references ats.candidate_application (organization_id, id),
  check (starts_at < ends_at)
);
create index interview_application_idx on ats.interview (organization_id, application_id);
create index interview_org_starts_idx on ats.interview (organization_id, starts_at);

create table ats.interview_question (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  role_family text not null,
  question_type text not null check (question_type in ('PHONE_SCREEN','AUTHENTICITY','DEPTH_PROBE','TECHNICAL','BEHAVIORAL')),
  prompt text not null,
  probe_json jsonb not null default '[]',
  rubric_json jsonb not null default '{}',
  display_order integer not null default 10,
  is_active boolean not null default true,
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, id)
);
create index interview_question_role_idx on ats.interview_question (organization_id, role_family) where is_active;

create table ats.interview_screening_evidence (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  interview_id uuid not null,
  evidence_type text not null check (evidence_type in ('IDENTITY','LINKEDIN_RESUME','ENVIRONMENT','EMPLOYMENT_TIMELINE','DEPTH_PROBE')),
  status text not null check (status in ('NOT_STARTED','VERIFIED','MISMATCH','CONCERN','CLEARED')),
  notes text,
  recorded_by uuid not null,
  recorded_at timestamptz not null default now(),
  unique (interview_id, evidence_type),
  foreign key (organization_id, interview_id) references ats.interview (organization_id, id)
);
create index interview_screening_evidence_interview_idx on ats.interview_screening_evidence (organization_id, interview_id);

create table ats.interview_assessment (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  interview_id uuid not null,
  assessment_type text not null check (assessment_type in ('QUESTION_SET','LIVE_CODING','TAKE_HOME','DEBUGGING')),
  title text not null,
  instructions text not null,
  time_limit_minutes integer check (time_limit_minutes between 5 and 240),
  status text not null default 'DRAFT' check (status in ('DRAFT','ASSIGNED','IN_PROGRESS','SUBMITTED','REVIEWED','CANCELLED')),
  revision integer not null default 1,
  created_by uuid not null,
  created_at timestamptz not null default now(),
  unique (organization_id, id),
  foreign key (organization_id, interview_id) references ats.interview (organization_id, id)
);
create index interview_assessment_interview_idx on ats.interview_assessment (organization_id, interview_id);

create table ats.interview_response (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  interview_id uuid not null,
  question_id uuid,
  assessment_id uuid,
  response_notes text,
  rating numeric(2,1) check (rating between 0 and 5),
  evidence_json jsonb not null default '{}',
  recorded_by uuid not null,
  recorded_at timestamptz not null default now(),
  foreign key (organization_id, interview_id) references ats.interview (organization_id, id),
  foreign key (organization_id, question_id) references ats.interview_question (organization_id, id),
  foreign key (organization_id, assessment_id) references ats.interview_assessment (organization_id, id),
  check (question_id is not null or assessment_id is not null)
);
create index interview_response_interview_idx on ats.interview_response (organization_id, interview_id);
create index interview_response_question_idx on ats.interview_response (organization_id, question_id) where question_id is not null;
create index interview_response_assessment_idx on ats.interview_response (organization_id, assessment_id) where assessment_id is not null;

-- A scorecard is a named person's recommendation with evidence; nothing here decides a hire.
create table ats.interview_scorecard (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  interview_id uuid not null,
  interviewer_auth_user_id uuid not null,
  identity_score numeric(2,1) check (identity_score between 0 and 5),
  depth_score numeric(2,1) check (depth_score between 0 and 5),
  communication_score numeric(2,1) check (communication_score between 0 and 5),
  technical_score numeric(2,1) check (technical_score between 0 and 5),
  recommendation text not null check (recommendation in ('ADVANCE','HOLD','REJECT')),
  decision_evidence text not null check (btrim(decision_evidence) <> ''),
  submitted_at timestamptz,
  created_at timestamptz not null default now(),
  unique (interview_id, interviewer_auth_user_id),
  foreign key (organization_id, interview_id) references ats.interview (organization_id, id)
);
create index interview_scorecard_interview_idx on ats.interview_scorecard (organization_id, interview_id);

create table ats.rating_improvement_request (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  interview_id uuid not null,
  recorded_score numeric(3,2) not null check (recorded_score between 0 and 5),
  target_score numeric(3,2) not null check (target_score between 0 and 5),
  hypothetical_lift numeric(3,2) generated always as (target_score - recorded_score) stored,
  state text not null default 'DRAFT' check (state in ('DRAFT','REQUESTED','DEFENSE_SCHEDULED','DECIDED','CANCELLED')),
  requested_by uuid not null,
  requested_at timestamptz,
  decision_notes text,
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  foreign key (organization_id, interview_id) references ats.interview (organization_id, id)
);
create index rating_improvement_request_interview_idx on ats.rating_improvement_request (organization_id, interview_id);

-- ---------- offers ----------
create table ats.offer (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  application_id uuid not null,
  version_no integer not null default 1,
  engagement_type text check (engagement_type in ('W2','C2C','1099','FULL_TIME')),
  pay_rate numeric(12,2) check (pay_rate >= 0),
  bill_rate numeric(12,2) check (bill_rate >= 0),
  rate_unit text not null default 'HOUR' check (rate_unit in ('HOUR','DAY','MONTH','YEAR')),
  currency_code text not null default 'USD' check (currency_code ~ '^[A-Z]{3}$'),
  start_date date,
  end_date date,
  status text not null default 'DRAFT' check (status in ('DRAFT','PENDING_APPROVAL','APPROVED','REJECTED','SENT','ACCEPTED','DECLINED','WITHDRAWN','EXPIRED')),
  approved_by uuid,
  approved_at timestamptz,
  accepted_at timestamptz,
  revision integer not null default 1,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid(),
  updated_at timestamptz not null default now(),
  unique (organization_id, application_id, version_no),
  foreign key (organization_id, application_id) references ats.candidate_application (organization_id, id),
  check ((status = 'ACCEPTED') = (accepted_at is not null)),
  check (end_date is null or start_date is null or start_date <= end_date)
);

-- ---------- vendor operations ----------
create table ats.vendor_requisition_quota (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  opening_id uuid not null,
  vendor_id uuid not null references mfin.vendor(id),
  quota_limit integer not null check (quota_limit > 0),
  consumed_count integer not null default 0 check (consumed_count >= 0),
  revision integer not null default 1,
  updated_at timestamptz not null default now(),
  check (consumed_count <= quota_limit),
  unique (organization_id, opening_id, vendor_id),
  foreign key (organization_id, opening_id) references ats.job_opening (organization_id, id)
);
create index vendor_requisition_quota_vendor_idx on ats.vendor_requisition_quota (vendor_id);

create table ats.sla_clock (
  id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  entity_type text not null check (entity_type in ('OPENING','SUBMISSION','INTERVIEW_FEEDBACK','VENDOR_RESPONSE')),
  entity_id uuid not null,
  starts_at timestamptz not null,
  due_at timestamptz not null,
  paused_at timestamptz,
  completed_at timestamptz,
  state text not null default 'HEALTHY' check (state in ('HEALTHY','WARNING','CRITICAL','BREACHED','COMPLETED','PAUSED')),
  revision integer not null default 1,
  unique (organization_id, entity_type, entity_id),
  check (starts_at < due_at)
);
create index sla_clock_open_due_idx on ats.sla_clock (organization_id, due_at) where completed_at is null;

create table ats.vendor_metric_point (
  id bigint generated always as identity primary key,
  organization_id bigint not null references admin.organization(organization_id),
  vendor_id uuid not null references mfin.vendor(id),
  metric_code text not null check (metric_code in ('BILLED_HOURS','GROSS_BILLING','CASHFLOW','TIMESHEET_COMPLIANCE')),
  period_start date not null,
  period_end date not null,
  numeric_value numeric(16,2) not null,
  source_revision text not null,
  recorded_at timestamptz not null default now(),
  unique (organization_id, vendor_id, metric_code, period_start, period_end),
  check (period_start <= period_end)
);
create index vendor_metric_point_vendor_idx on ats.vendor_metric_point (vendor_id);

-- ---------- triggers ----------
do $$
declare t text;
begin
  foreach t in array array['job_opening','candidate','candidate_document','vendor_contact','setup_step','interview_question'] loop
    execute format('create trigger %I before insert or update on ats.%I for each row execute function ats.tg_touch_row()', t || '_touch', t);
  end loop;
end $$;

-- ---------- row level security ----------
do $$
declare
  r record;
  v_all text[] := array['ATS_DASHBOARD','ATS_OPENING','ATS_CANDIDATE','ATS_PIPELINE','ATS_SUBMISSION','ATS_INTERVIEW','ATS_OFFER','ATS_VENDOR','ATS_REPORT'];
begin
  for r in
    select * from (values
      ('job_opening',                  v_all,                                                                             array['ATS_OPENING']),
      ('candidate',                    v_all,                                                                             array['ATS_CANDIDATE']),
      ('candidate_document',           array['ATS_CANDIDATE','ATS_SUBMISSION'],                                            array['ATS_CANDIDATE']),
      ('vendor_contact',               array['ATS_VENDOR','ATS_SUBMISSION','ATS_OPENING'],                                 array['ATS_VENDOR']),
      ('setup_step',                   array['ATS_SETUP','ATS_DASHBOARD'],                                                 array['ATS_SETUP']),
      ('interview_question',           array['ATS_INTERVIEW','ATS_SETUP'],                                                 array['ATS_INTERVIEW','ATS_SETUP']),
      ('candidate_application',        v_all,                                                                             null::text[]),
      ('stage_history',                array['ATS_PIPELINE','ATS_CANDIDATE','ATS_REPORT'],                                 null),
      ('rtr_authorization',            array['ATS_CANDIDATE','ATS_SUBMISSION','ATS_PIPELINE'],                             null),
      ('submission',                   array['ATS_SUBMISSION','ATS_PIPELINE','ATS_CANDIDATE','ATS_VENDOR','ATS_DASHBOARD','ATS_REPORT'], null),
      ('submission_event',             array['ATS_SUBMISSION','ATS_CANDIDATE','ATS_VENDOR'],                               null),
      ('interview',                    array['ATS_INTERVIEW','ATS_PIPELINE','ATS_CANDIDATE','ATS_DASHBOARD'],              null),
      ('interview_screening_evidence', array['ATS_INTERVIEW'],                                                             null),
      ('interview_assessment',         array['ATS_INTERVIEW'],                                                             null),
      ('interview_response',           array['ATS_INTERVIEW'],                                                             null),
      ('interview_scorecard',          array['ATS_INTERVIEW'],                                                             null),
      ('rating_improvement_request',   array['ATS_INTERVIEW'],                                                             null),
      ('offer',                        array['ATS_OFFER','ATS_HANDOFF'],                                                   null),
      ('vendor_requisition_quota',     array['ATS_OPENING','ATS_VENDOR','ATS_SUBMISSION'],                                 null),
      ('sla_clock',                    array['ATS_DASHBOARD','ATS_OPENING','ATS_SUBMISSION','ATS_INTERVIEW','ATS_VENDOR','ATS_REPORT'], null),
      ('vendor_metric_point',          array['ATS_VENDOR','ATS_REPORT'],                                                   null)
    ) as x(tbl, read_codes, write_codes)
  loop
    execute format('alter table ats.%I enable row level security', r.tbl);
    execute format('alter table ats.%I force row level security', r.tbl);
    execute format('revoke all on ats.%I from public, anon, authenticated', r.tbl);
    execute format('grant select on ats.%I to authenticated', r.tbl);
    execute format('grant all on ats.%I to service_role', r.tbl);
    execute format('create policy active_organization_only on ats.%I as restrictive for all to authenticated using (organization_id = (select admin.fn_caller_organization_id())) with check (organization_id = (select admin.fn_caller_organization_id()))', r.tbl);
    execute format('create policy must_change_password_guard on ats.%I as restrictive for all to authenticated using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true)', r.tbl);
    execute format('create policy %I on ats.%I for select to authenticated using ((select ats.fn_can(%L::text[], ''READ'')))', r.tbl || '_read', r.tbl, r.read_codes);
    if r.write_codes is not null then
      execute format('grant insert, update on ats.%I to authenticated', r.tbl);
      execute format('create policy %I on ats.%I for insert to authenticated with check ((select ats.fn_can(%L::text[], ''CREATE'')))', r.tbl || '_create', r.tbl, r.write_codes);
      execute format('create policy %I on ats.%I for update to authenticated using ((select ats.fn_can(%L::text[], ''UPDATE''))) with check ((select ats.fn_can(%L::text[], ''UPDATE'')))', r.tbl || '_update', r.tbl, r.write_codes, r.write_codes);
    end if;
  end loop;
end $$;

revoke all on all sequences in schema ats from public, anon;
grant usage on sequence ats.opening_code_seq, ats.candidate_number_seq to authenticated;
grant usage on all sequences in schema ats to service_role;
revoke all on function ats.fn_can(text[], text) from public, anon;
grant execute on function ats.fn_can(text[], text) to authenticated, service_role;
revoke all on function ats.tg_touch_row() from public, anon, authenticated;

comment on schema ats is 'Druthion ATS: consulting job openings, candidates, pipeline, submissions, interviews, offers. Employee creation stays in wfo.';

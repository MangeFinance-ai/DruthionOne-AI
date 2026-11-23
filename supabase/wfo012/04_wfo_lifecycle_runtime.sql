-- WFO-012 / 04 -- Runtime journey objects. NOT APPLIED. Prerequisites: 01, 02, 03.
-- Rollback: rollbacks/04_wfo_lifecycle_runtime_rollback.sql
--
-- Identities kept distinct: template version (03) -> journey (wfo_employee_process) -> runtime task
-- (wfo.wfo_task, canonical, 0 live rows) + 1:1 lifecycle extension -> evidence link -> approval.
-- Status, owner and due date live ONLY on wfo.wfo_task; the extension never duplicates them.
-- All writes go through the SECURITY DEFINER functions in file 05; tables are read-only to clients
-- except where noted.
begin;

-- General-purpose task fields missing from wfo.wfo_task (live columns verified 2026-10-01).
alter table wfo.wfo_task
  add column task_number text,
  add column source_code text not null default 'MANUAL' check (source_code in ('MANUAL','LIFECYCLE')),
  add column completed_at timestamptz,
  add column completed_by bigint references admin.app_user(user_id) on delete restrict,
  add column cancellation_reason text,
  add constraint wfo_task_org_task_key unique (organization_id, task_id),
  add constraint wfo_task_number_key unique (organization_id, task_number);

create table wfo.wfo_employee_process (
  employee_process_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  employee_id uuid not null,
  process_template_id uuid not null,
  template_version_number integer not null,
  journey_type text not null check (journey_type in ('ONBOARDING','OFFBOARDING')),
  country_code text not null check (country_code in ('US','INDIA')),
  worker_type text not null check (worker_type in ('FULL_TIME','CONTRACTOR','C2C','TEMPORARY_CONTRACTOR')),
  -- Rehire: same employee identity, new episode number.
  employment_episode integer not null default 1 check (employment_episode >= 1),
  process_status text not null default 'ACTIVE' check (process_status in ('NOT_STARTED','ACTIVE','PAUSED','COMPLETED','CANCELLED')),
  is_urgent_revocation boolean not null default false,
  planned_start_date date,
  effective_date date,
  started_at timestamptz not null default now(),
  completed_at timestamptz,
  client_request_id uuid not null,
  correlation_id uuid not null default gen_random_uuid(),
  -- Context and requirement snapshot captured at initiation; never re-derived from the live template.
  snapshot_jsonb jsonb not null check (jsonb_typeof(snapshot_jsonb) = 'object'),
  created_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_at timestamptz not null default now(),
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict,
  foreign key (organization_id, process_template_id) references wfo.wfo_process_template(organization_id, process_template_id) on delete restrict,
  unique (organization_id, client_request_id),
  unique (organization_id, employee_process_id)
);
-- One open journey per person/episode/type.
create unique index wfo_employee_process_one_open on wfo.wfo_employee_process (organization_id, employee_id, employment_episode, journey_type)
  where process_status in ('NOT_STARTED','ACTIVE','PAUSED');

create table wfo.wfo_lifecycle_task (
  lifecycle_task_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_process_id uuid not null,
  wfo_task_id uuid not null unique,
  source_template_task_id uuid,
  task_code text not null,
  phase_code text not null,
  phase_order integer not null,
  task_order integer not null,
  swim_lane_persona text not null check (swim_lane_persona in ('EMPLOYEE','MANAGER','HR','IT','PAYROLL','FACILITIES','FINANCE','LEGAL')),
  task_kind text[] not null,
  requires_approval boolean not null default false,
  approval_strategy text,
  is_security_revocation boolean not null default false,
  snapshot_jsonb jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  foreign key (organization_id, employee_process_id) references wfo.wfo_employee_process(organization_id, employee_process_id) on delete restrict,
  foreign key (organization_id, wfo_task_id) references wfo.wfo_task(organization_id, task_id) on delete restrict,
  unique (employee_process_id, task_code),
  unique (organization_id, employee_process_id, lifecycle_task_id)
);

create table wfo.wfo_lifecycle_task_dependency (
  lifecycle_task_dependency_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_process_id uuid not null,
  lifecycle_task_id uuid not null,
  depends_on_lifecycle_task_id uuid not null,
  dependency_type text not null check (dependency_type in ('COMPLETION_REQUIRED','APPROVAL_REQUIRED')),
  foreign key (organization_id, employee_process_id, lifecycle_task_id)
    references wfo.wfo_lifecycle_task(organization_id, employee_process_id, lifecycle_task_id) on delete restrict,
  foreign key (organization_id, employee_process_id, depends_on_lifecycle_task_id)
    references wfo.wfo_lifecycle_task(organization_id, employee_process_id, lifecycle_task_id) on delete restrict,
  check (lifecycle_task_id <> depends_on_lifecycle_task_id),
  unique (lifecycle_task_id, depends_on_lifecycle_task_id)
);

-- Per-journey requirement snapshot: published template rows copied at initiation.
create table wfo.wfo_lifecycle_requirement (
  lifecycle_requirement_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_process_id uuid not null,
  lifecycle_task_id uuid not null,
  source_requirement_id uuid,
  requirement_code text not null,
  requirement_name text not null,
  requirement_level text not null check (requirement_level in ('REQUIRED','OPTIONAL')),  -- CONDITIONAL resolved at initiation
  satisfaction_rule text not null check (satisfaction_rule in ('ONE_OF','ALL_OF','COMBINATION')),
  min_accepted integer,
  accepted_document_type_ids uuid[] not null check (cardinality(accepted_document_type_ids) > 0),
  checkpoint_phase_code text not null,
  requires_review boolean not null,
  allow_reuse_of_accepted boolean not null,
  -- Approved exception: actor + reason + time, never a silent downgrade to OPTIONAL.
  exception_approved_by bigint references admin.app_user(user_id) on delete restrict,
  exception_approved_at timestamptz,
  exception_reason text,
  foreign key (organization_id, employee_process_id, lifecycle_task_id)
    references wfo.wfo_lifecycle_task(organization_id, employee_process_id, lifecycle_task_id) on delete restrict,
  unique (employee_process_id, requirement_code),
  unique (organization_id, lifecycle_requirement_id),
  check ((exception_approved_by is null) = (exception_reason is null))
);

create table wfo.wfo_lifecycle_task_evidence (
  lifecycle_task_evidence_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  lifecycle_requirement_id uuid not null,
  employee_document_id uuid not null,
  linked_at timestamptz not null default now(),
  linked_by bigint references admin.app_user(user_id) on delete restrict,
  -- Frozen when the owning task completes: which evidence version satisfied it.
  satisfied_completion boolean not null default false,
  foreign key (organization_id, lifecycle_requirement_id)
    references wfo.wfo_lifecycle_requirement(organization_id, lifecycle_requirement_id) on delete restrict,
  foreign key (organization_id, employee_document_id)
    references wfo.wfo_employee_document(organization_id, employee_document_id) on delete restrict,
  unique (lifecycle_requirement_id, employee_document_id)
);

create table wfo.wfo_lifecycle_task_approval (
  lifecycle_task_approval_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null,
  employee_process_id uuid not null,
  lifecycle_task_id uuid not null,
  approver_employee_id uuid,
  approval_status text not null default 'PENDING' check (approval_status in ('PENDING','APPROVED','REJECTED')),
  requested_at timestamptz not null default now(),
  decided_at timestamptz,
  decided_by bigint references admin.app_user(user_id) on delete restrict,
  decision_comment text,
  foreign key (organization_id, employee_process_id, lifecycle_task_id)
    references wfo.wfo_lifecycle_task(organization_id, employee_process_id, lifecycle_task_id) on delete restrict,
  foreign key (organization_id, approver_employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict,
  check (approval_status = 'PENDING' or (decided_at is not null and decided_by is not null))
);

-- Transactional outbox. Nothing consumes it in WFO-012: no email, Azure or ServiceNow execution.
create table wfo.wfo_integration_event (
  event_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  employee_process_id uuid,
  event_type text not null check (event_type in ('ONBOARDING_JOURNEY_STARTED','EMPLOYEE_START_DATE_CHANGED','LIFECYCLE_TASK_COMPLETED',
    'LIFECYCLE_TASK_APPROVED','ONBOARDING_JOURNEY_COMPLETED','OFFBOARDING_JOURNEY_STARTED','EMPLOYMENT_TERMINATION_EFFECTIVE','OFFBOARDING_JOURNEY_COMPLETED')),
  event_version integer not null default 1,
  correlation_id uuid not null,
  idempotency_key text not null,
  -- Identifiers only (ids, codes, dates). Never names, document numbers or file paths.
  payload jsonb not null default '{}'::jsonb,
  processing_status text not null default 'PENDING' check (processing_status in ('PENDING','PROCESSING','PROCESSED','FAILED','DISCARDED')),
  attempt_count integer not null default 0,
  available_at timestamptz not null default now(),
  processed_at timestamptz,
  last_error text,
  created_at timestamptz not null default now(),
  foreign key (organization_id, employee_process_id) references wfo.wfo_employee_process(organization_id, employee_process_id) on delete restrict,
  unique (organization_id, idempotency_key)
);

-- Grants: clients read only. Writes are function-owned.
do $$
declare t text;
begin
  foreach t in array array['wfo_employee_process','wfo_lifecycle_task','wfo_lifecycle_task_dependency','wfo_lifecycle_requirement',
                           'wfo_lifecycle_task_evidence','wfo_lifecycle_task_approval','wfo_integration_event'] loop
    execute format('grant select on wfo.%I to authenticated', t);
    execute format('grant all on wfo.%I to service_role', t);
    execute format('alter table wfo.%I enable row level security', t);
    execute format($p$create policy active_organization_only on wfo.%I as restrictive for all to authenticated
      using (organization_id = (select admin.fn_caller_organization_id()))$p$, t);
    execute format($p$create policy must_change_password_guard on wfo.%I as restrictive for all to authenticated
      using ((select admin.fn_session_must_change_password()) is not true)$p$, t);
  end loop;
end $$;
revoke select on wfo.wfo_integration_event from authenticated;

-- HR lifecycle readers see whole journeys.
create policy wfo_employee_process_hr_select on wfo.wfo_employee_process for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_LIFECYCLE'], 'READ'));
-- The subject employee sees their own journey header.
create policy wfo_employee_process_self_select on wfo.wfo_employee_process for select to authenticated
  using (employee_id = wfo.fn_current_employee_id());

-- Lane visibility: HR lifecycle readers see every lane. Anyone else sees a lifecycle task only when its
-- wfo_task is assigned to them -- hidden-lane titles/owners never leave the server.
create policy wfo_lifecycle_task_select on wfo.wfo_lifecycle_task for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_LIFECYCLE'], 'READ')
    or exists (select 1 from wfo.wfo_task t where t.task_id = wfo_lifecycle_task.wfo_task_id
               and t.assigned_employee_id = wfo.fn_current_employee_id()));
create policy wfo_lifecycle_task_dependency_select on wfo.wfo_lifecycle_task_dependency for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_LIFECYCLE'], 'READ'));
create policy wfo_lifecycle_requirement_select on wfo.wfo_lifecycle_requirement for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_LIFECYCLE','WFO_HR_DOC_COMPLIANCE'], 'READ')
    or exists (select 1 from wfo.wfo_employee_process p where p.employee_process_id = wfo_lifecycle_requirement.employee_process_id
               and p.employee_id = wfo.fn_current_employee_id()));
create policy wfo_lifecycle_task_evidence_select on wfo.wfo_lifecycle_task_evidence for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_LIFECYCLE','WFO_HR_DOC_COMPLIANCE'], 'READ')
    or exists (select 1 from wfo.wfo_lifecycle_requirement r join wfo.wfo_employee_process p on p.employee_process_id = r.employee_process_id
               where r.lifecycle_requirement_id = wfo_lifecycle_task_evidence.lifecycle_requirement_id
                 and p.employee_id = wfo.fn_current_employee_id()));
create policy wfo_lifecycle_task_approval_select on wfo.wfo_lifecycle_task_approval for select to authenticated
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_LIFECYCLE'], 'READ')
    or approver_employee_id = wfo.fn_current_employee_id());

create trigger trg_wfo_employee_process_stamp_audit before insert or update on wfo.wfo_employee_process
  for each row execute function wfo.fn_wfo_operations_stamp_audit('employee_id','process_template_id','client_request_id','snapshot_jsonb');

commit;
notify pgrst, 'reload schema';

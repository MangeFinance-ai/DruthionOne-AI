-- Workforce Ops operational core. All permanent objects live in wfo.
-- This is intentionally a Druthion-native translation of the DTS source model,
-- not a copy of its separate dts/public schema or its authentication layer.
begin;

do $$ begin
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then
    raise exception 'Missing admin.fn_has_interface_privilege_in_org; refusing to create Workforce policies.';
  end if;
end $$;

create table if not exists wfo.wfo_person (
  person_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  first_name text not null, last_name text not null, work_email text, title text, employment_type text not null default 'employee', employment_status text not null default 'active',
  bench_status text not null default 'available', available_from date, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_person_status check (employment_status in ('prospective','active','on_leave','on_notice','suspended','terminated')),
  constraint wfo_person_bench check (bench_status in ('available','partially_allocated','allocated','unavailable','exited'))
);
create unique index if not exists wfo_person_org_email_key on wfo.wfo_person (organization_id, lower(work_email)) where work_email is not null;

create table if not exists wfo.wfo_project (
  project_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  project_code text not null, project_name text not null, client_name text, status text not null default 'planned', description text, start_date date, end_date date, is_billable boolean not null default true,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_project_status check (status in ('planned','active','on_hold','completed','cancelled')), constraint wfo_project_dates check (end_date is null or start_date is null or end_date >= start_date)
);
create unique index if not exists wfo_project_org_code_key on wfo.wfo_project (organization_id, upper(project_code));

create table if not exists wfo.wfo_timesheet (
  timesheet_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  person_id uuid not null references wfo.wfo_person(person_id) on delete restrict, week_start date not null, status text not null default 'draft', total_hours numeric(7,2) not null default 0 check (total_hours >= 0), note text,
  submitted_at timestamptz, decided_at timestamptz, decision_note text, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_timesheet_status check (status in ('draft','submitted','approved','rejected'))
);
create unique index if not exists wfo_timesheet_person_week_key on wfo.wfo_timesheet (person_id, week_start);

create table if not exists wfo.wfo_leave_request (
  leave_request_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  person_id uuid not null references wfo.wfo_person(person_id) on delete restrict, leave_type text not null default 'annual', start_date date not null, end_date date not null, days numeric(6,2) not null check (days > 0), reason text, status text not null default 'pending', decided_at timestamptz, decision_note text,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_leave_status check (status in ('pending','approved','rejected','cancelled')), constraint wfo_leave_dates check (end_date >= start_date)
);

create table if not exists wfo.wfo_task (
  task_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  title text not null, description text, status text not null default 'open', priority text not null default 'medium', due_date date, assigned_person_id uuid references wfo.wfo_person(person_id) on delete restrict,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_task_status check (status in ('open','in_progress','blocked','done','cancelled')), constraint wfo_task_priority check (priority in ('low','medium','high','urgent'))
);

-- Every read includes the dashboard interface because dashboard metrics are an
-- aggregate of the same operational records. Writes remain scoped to their
-- owning work area; no screen gains rights through a generic workforce role.
alter table wfo.wfo_person enable row level security;
alter table wfo.wfo_project enable row level security;
alter table wfo.wfo_timesheet enable row level security;
alter table wfo.wfo_leave_request enable row level security;
alter table wfo.wfo_task enable row level security;

drop policy if exists wfo_person_read on wfo.wfo_person;
drop policy if exists wfo_project_read on wfo.wfo_project;
drop policy if exists wfo_timesheet_read on wfo.wfo_timesheet;
drop policy if exists wfo_leave_read on wfo.wfo_leave_request;
drop policy if exists wfo_task_read on wfo.wfo_task;
drop policy if exists wfo_person_create on wfo.wfo_person;
drop policy if exists wfo_person_update on wfo.wfo_person;
drop policy if exists wfo_person_delete on wfo.wfo_person;
drop policy if exists wfo_project_create on wfo.wfo_project;
drop policy if exists wfo_project_update on wfo.wfo_project;
drop policy if exists wfo_project_delete on wfo.wfo_project;
drop policy if exists wfo_timesheet_create on wfo.wfo_timesheet;
drop policy if exists wfo_timesheet_update on wfo.wfo_timesheet;
drop policy if exists wfo_timesheet_delete on wfo.wfo_timesheet;
drop policy if exists wfo_leave_create on wfo.wfo_leave_request;
drop policy if exists wfo_leave_update on wfo.wfo_leave_request;
drop policy if exists wfo_leave_delete on wfo.wfo_leave_request;
drop policy if exists wfo_task_create on wfo.wfo_task;
drop policy if exists wfo_task_update on wfo.wfo_task;
drop policy if exists wfo_task_delete on wfo.wfo_task;
create policy wfo_person_read on wfo.wfo_person for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DASHBOARD','WFO_RESOURCES'], 'READ'));
create policy wfo_project_read on wfo.wfo_project for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DASHBOARD','WFO_PROJECTS'], 'READ'));
create policy wfo_timesheet_read on wfo.wfo_timesheet for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DASHBOARD','WFO_TIMESHEETS'], 'READ'));
create policy wfo_leave_read on wfo.wfo_leave_request for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DASHBOARD','WFO_LEAVE'], 'READ'));
create policy wfo_task_read on wfo.wfo_task for select to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_DASHBOARD','WFO_TASKS'], 'READ'));

create policy wfo_person_create on wfo.wfo_person for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES'], 'CREATE'));
create policy wfo_person_update on wfo.wfo_person for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES'], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES'], 'UPDATE'));
create policy wfo_person_delete on wfo.wfo_person for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES'], 'DELETE'));
create policy wfo_project_create on wfo.wfo_project for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'CREATE'));
create policy wfo_project_update on wfo.wfo_project for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'UPDATE'));
create policy wfo_project_delete on wfo.wfo_project for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_PROJECTS'], 'DELETE'));
create policy wfo_timesheet_create on wfo.wfo_timesheet for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'CREATE'));
create policy wfo_timesheet_update on wfo.wfo_timesheet for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'UPDATE'));
create policy wfo_timesheet_delete on wfo.wfo_timesheet for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'DELETE'));
create policy wfo_leave_create on wfo.wfo_leave_request for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_LEAVE'], 'CREATE'));
create policy wfo_leave_update on wfo.wfo_leave_request for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_LEAVE'], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_LEAVE'], 'UPDATE'));
create policy wfo_leave_delete on wfo.wfo_leave_request for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_LEAVE'], 'DELETE'));
create policy wfo_task_create on wfo.wfo_task for insert to authenticated with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TASKS'], 'CREATE'));
create policy wfo_task_update on wfo.wfo_task for update to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TASKS'], 'UPDATE')) with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TASKS'], 'UPDATE'));
create policy wfo_task_delete on wfo.wfo_task for delete to authenticated using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TASKS'], 'DELETE'));

grant select, insert, update, delete on wfo.wfo_person, wfo.wfo_project, wfo.wfo_timesheet, wfo.wfo_leave_request, wfo.wfo_task to authenticated;
commit;

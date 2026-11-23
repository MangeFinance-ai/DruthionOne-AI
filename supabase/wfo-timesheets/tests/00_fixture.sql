-- DISPOSABLE LOCAL FIXTURE ONLY. Never run against a connected Supabase project.
-- Stand-ins for the live objects 01 touches, copied from the live catalog read of 2026-10-01:
-- wfo_timesheet (columns, constraints, policies, grants, audit trigger), wfo_employee (the columns used),
-- wfo_project, wfo_employee_project, the privilege vocabulary WITHOUT 'APPROVE', and the admin helper functions.
-- Caller identity is driven by session settings test.uid (auth.uid()) and test.org (active organization).
create role authenticated nologin; create role anon nologin; create role service_role nologin bypassrls;
create schema auth; create schema admin; create schema wfo;
grant usage on schema auth, admin, wfo to authenticated, anon;

create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
grant execute on function auth.uid() to authenticated, anon;

create table admin.organization (organization_id bigint primary key);
create table admin.app_user (user_id bigint primary key, auth_user_id uuid);
create table admin.application (application_id bigint primary key, application_code text);
create table admin.application_module (module_id bigint primary key, application_id bigint not null references admin.application,
  module_code varchar, module_name varchar, status boolean default true, display_order int default 0);
create table admin.application_interface (interface_id bigserial primary key, application_id bigint not null references admin.application,
  module_id bigint not null references admin.application_module, parent_interface_id bigint references admin.application_interface,
  interface_code varchar not null, interface_name varchar not null, interface_description varchar, interface_type text,
  route text check (route is null or char_length(route) <= 2000), component_key text, is_navigable boolean not null default true,
  display_order int not null default 0, status boolean not null default true, created_at timestamptz default now(), updated_at timestamptz default now());
create table admin.role_interface_privilege (interface_id bigint, privilege_id bigint);
create table admin.privilege (privilege_id bigint generated always as identity primary key, privilege_code varchar not null unique,
  privilege_name varchar not null, privilege_description varchar, status boolean not null default true,
  created_at timestamptz not null default now(), updated_at timestamptz not null default now());
insert into admin.privilege (privilege_code, privilege_name) values ('CREATE','Create'),('READ','Read'),('UPDATE','Update'),('DELETE','Delete'),('FULL_ACCESS','Full Access');
create table admin.test_grant (auth_uid uuid, organization_id bigint, code text, privilege text);

create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
create function admin.fn_caller_user_id() returns bigint language sql stable security definer as $$ select user_id from admin.app_user where auth_user_id = auth.uid() $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select false $$;
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text default 'READ') returns boolean
language sql stable security definer as $$
  select exists (select 1 from admin.test_grant g where g.auth_uid = auth.uid() and g.organization_id = p_org
                 and g.code = any(p_codes) and g.privilege = p_priv) $$;
grant execute on all functions in schema admin to authenticated, anon;

insert into admin.organization values (1), (2);
insert into admin.app_user values (101,'00000000-0000-0000-0000-000000000001'),(102,'00000000-0000-0000-0000-000000000002'),
  (103,'00000000-0000-0000-0000-000000000003'),(104,'00000000-0000-0000-0000-000000000004'),
  (105,'00000000-0000-0000-0000-000000000005'),(106,'00000000-0000-0000-0000-000000000006');
insert into admin.application values (5, 'WFO');
insert into admin.application_module (module_id, application_id, module_code, module_name) values
  (11,5,'WFO_PEOPLE','People'),(19,5,'WFO_SELF','My Workspace'),(20,5,'WFO_TEAM','My Team'),(22,5,'WFO_REPORTS','Reports');
insert into admin.application_interface (application_id, module_id, interface_code, interface_name, interface_type, route, component_key, display_order) values
  (5,11,'WFO_HR_TIMESHEET','Timesheets','PAGE','/wfo/people/timesheets','wfo.timesheets',50),
  (5,20,'WFO_TEAM_TIMESHEET','Team Timesheets','PAGE','/wfo/team/timesheets','wfo.coming-soon',30),
  (5,22,'WFO_RPT_TIMESHEET','Timesheet Reports','PAGE','/wfo/reports/timesheets','wfo.coming-soon',40),
  (5,19,'WFO_MY_PROFILE','My Profile','PAGE','/wfo/me','wfo.my-profile',10),
  (5,19,'WFO_MY_TASK','My Tasks','PAGE','/wfo/me/tasks','wfo.coming-soon',20);

-- ---- wfo_employee (only the live columns this feature reads or constrains)
create table wfo.wfo_employee (
  employee_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization,
  first_name text not null, last_name text not null, employee_number text not null,
  employment_status text not null default 'active', manager_employee_id uuid, auth_user_id uuid,
  created_at timestamptz not null default now(),
  constraint wfo_employee_org_employee_key unique (organization_id, employee_id),
  constraint wfo_employee_manager_fkey foreign key (organization_id, manager_employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict,
  constraint wfo_employee_not_own_manager check (manager_employee_id is distinct from employee_id));
create unique index wfo_employee_auth_user_id_key on wfo.wfo_employee (organization_id, auth_user_id) where auth_user_id is not null;
create function wfo.fn_current_employee_id() returns uuid language sql stable security definer set search_path = wfo, admin, pg_temp as $$
  select e.employee_id from wfo.wfo_employee e where e.auth_user_id = auth.uid() and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated' order by e.created_at desc limit 1 $$;
grant execute on function wfo.fn_current_employee_id() to authenticated;
-- E1 reports to M1; E2 does not.
insert into wfo.wfo_employee (employee_id, organization_id, first_name, last_name, employee_number, auth_user_id, manager_employee_id) values
  ('e0000000-0000-0000-0000-000000000002', 1, 'Mia',   'Manager', 'EMP-2', '00000000-0000-0000-0000-000000000002', null),
  ('e0000000-0000-0000-0000-000000000001', 1, 'Eve',   'Employee','EMP-1', '00000000-0000-0000-0000-000000000001', 'e0000000-0000-0000-0000-000000000002'),
  ('e0000000-0000-0000-0000-000000000003', 1, 'Hana',  'HR',      'EMP-3', '00000000-0000-0000-0000-000000000003', null),
  ('e0000000-0000-0000-0000-000000000006', 1, 'Eli',   'Other',   'EMP-6', '00000000-0000-0000-0000-000000000006', null),
  ('e0000000-0000-0000-0000-000000000004', 2, 'Xia',   'Org2',    'EMP-4', '00000000-0000-0000-0000-000000000004', null),
  ('e0000000-0000-0000-0000-000000000005', 2, 'Hugo',  'HR2',     'EMP-5', '00000000-0000-0000-0000-000000000005', null);

-- ---- projects and assignments (assignments have only a primary key, as live)
create table wfo.wfo_project (
  project_id uuid primary key default gen_random_uuid(), organization_id bigint not null references admin.organization,
  project_code text not null, project_name text not null, client_name text, status text not null default 'planned',
  is_billable boolean not null default true, created_at timestamptz not null default now(),
  constraint wfo_project_org_project_key unique (organization_id, project_id));
create table wfo.wfo_employee_project (
  employee_project_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null, project_id uuid not null,
  allocation_percent numeric not null default 100, start_date date not null, end_date date, is_billable boolean not null default true,
  status text not null default 'planned' check (status in ('planned','active','completed','cancelled')),
  constraint wfo_employee_project_employee_fkey foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id),
  constraint wfo_employee_project_project_fkey foreign key (organization_id, project_id) references wfo.wfo_project(organization_id, project_id));
insert into wfo.wfo_project (project_id, organization_id, project_code, project_name) values
  ('00000000-0000-0000-0000-0000000000a1', 1, 'P1', 'Project One'), ('00000000-0000-0000-0000-0000000000a2', 1, 'P2', 'Unassigned'),
  ('00000000-0000-0000-0000-0000000000a3', 1, 'P3', 'Project Three'), ('00000000-0000-0000-0000-0000000000a9', 2, 'PX', 'Other Org');
insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, start_date, status)
select 1, e, '00000000-0000-0000-0000-0000000000a1', date '2026-01-01', 'active'
  from unnest(array['e0000000-0000-0000-0000-000000000001','e0000000-0000-0000-0000-000000000002','e0000000-0000-0000-0000-000000000003','e0000000-0000-0000-0000-000000000006']::uuid[]) e;
insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, start_date, status) values
  (1, 'e0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000a3', '2026-01-01', 'active'),
  (2, 'e0000000-0000-0000-0000-000000000004', '00000000-0000-0000-0000-0000000000a9', '2026-01-01', 'active');

-- ---- wfo_timesheet exactly as audited live (pre-01)
create function wfo.fn_wfo_operations_stamp_audit() returns trigger language plpgsql security definer set search_path = wfo, pg_temp as $$
declare v_user_id bigint := admin.fn_caller_user_id(); v_col text;
begin
  if tg_op = 'INSERT' then new.created_by := v_user_id; new.created_at := now();
  else
    if new.organization_id is distinct from old.organization_id then raise exception '%.organization_id is immutable.', tg_table_name using errcode = '23514'; end if;
    foreach v_col in array tg_argv loop
      if (to_jsonb(new) ->> v_col) is distinct from (to_jsonb(old) ->> v_col) then raise exception '%.% is immutable.', tg_table_name, v_col using errcode = '23514'; end if;
    end loop;
    new.created_by := old.created_by; new.created_at := old.created_at;
  end if;
  new.updated_by := v_user_id; new.updated_at := now(); return new;
end $$;
create table wfo.wfo_timesheet (
  timesheet_id uuid not null default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null, week_start date not null,
  status text not null default 'draft', total_hours numeric not null default 0, note text, submitted_at timestamptz, decided_at timestamptz,
  decision_note text, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict, updated_by bigint references admin.app_user(user_id) on delete restrict,
  constraint wfo_timesheet_pkey primary key (timesheet_id),
  constraint wfo_timesheet_employee_fkey foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict,
  constraint wfo_timesheet_hours_max check (total_hours <= 168),
  constraint wfo_timesheet_organization_id_fkey foreign key (organization_id) references admin.organization(organization_id),
  constraint wfo_timesheet_status_check check (status = any (array['draft','submitted','approved','rejected'])),
  constraint wfo_timesheet_total_hours_check check (total_hours >= 0));
create trigger trg_wfo_timesheet_stamp_audit before insert or update on wfo.wfo_timesheet
  for each row execute function wfo.fn_wfo_operations_stamp_audit('timesheet_id', 'employee_id');
grant select, insert, update, delete on wfo.wfo_timesheet to authenticated;
grant all on wfo.wfo_timesheet to service_role;
alter table wfo.wfo_timesheet enable row level security;
create policy active_organization_only on wfo.wfo_timesheet as restrictive for all
  using ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())))
  with check ((organization_id is null) or (organization_id = (select admin.fn_caller_organization_id())));
create policy must_change_password_guard on wfo.wfo_timesheet as restrictive for all
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy wfo_timesheet_select on wfo.wfo_timesheet for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'READ'));
create policy wfo_timesheet_insert on wfo.wfo_timesheet for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'CREATE'));
create policy wfo_timesheet_update on wfo.wfo_timesheet for update using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'UPDATE'));
create policy wfo_timesheet_delete on wfo.wfo_timesheet for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_TIMESHEETS'], 'DELETE'));

-- ---- legacy rows that must survive 01 untouched (an approved one carrying hours, a draft carrying hours)
insert into wfo.wfo_timesheet (timesheet_id, organization_id, employee_id, week_start, status, total_hours, note, submitted_at, decided_at, decision_note) values
  ('11111111-0000-0000-0000-000000000001', 2, 'e0000000-0000-0000-0000-000000000004', '2026-06-01', 'approved', 40, 'legacy approved', '2026-06-05 10:00+00', '2026-06-06 10:00+00', null),
  ('11111111-0000-0000-0000-000000000002', 2, 'e0000000-0000-0000-0000-000000000004', '2026-06-08', 'draft', 12, 'legacy draft', null, null, null);

-- ---- grants (auth uid, org, interface, privilege). Nobody holds APPROVE in prod; here the fixture plays the future manual grant.
insert into admin.test_grant
select u, 1, c, p from (values ('00000000-0000-0000-0000-000000000001'::uuid), ('00000000-0000-0000-0000-000000000006'), ('00000000-0000-0000-0000-000000000002'), ('00000000-0000-0000-0000-000000000003')) a(u),
  (values ('WFO_MY_TIMESHEET','READ'),('WFO_MY_TIMESHEET','CREATE'),('WFO_MY_TIMESHEET','UPDATE')) b(c, p);
insert into admin.test_grant values
  ('00000000-0000-0000-0000-000000000002', 1, 'WFO_TEAM_TIMESHEET', 'READ'), ('00000000-0000-0000-0000-000000000002', 1, 'WFO_TEAM_TIMESHEET', 'APPROVE'),
  ('00000000-0000-0000-0000-000000000003', 1, 'WFO_HR_TIMESHEET', 'READ'),   ('00000000-0000-0000-0000-000000000003', 1, 'WFO_HR_TIMESHEET', 'APPROVE'),
  ('00000000-0000-0000-0000-000000000004', 2, 'WFO_MY_TIMESHEET', 'READ'),   ('00000000-0000-0000-0000-000000000004', 2, 'WFO_MY_TIMESHEET', 'CREATE'),
  ('00000000-0000-0000-0000-000000000004', 2, 'WFO_MY_TIMESHEET', 'UPDATE'),
  ('00000000-0000-0000-0000-000000000005', 2, 'WFO_HR_TIMESHEET', 'READ'),   ('00000000-0000-0000-0000-000000000005', 2, 'WFO_HR_TIMESHEET', 'APPROVE');

-- ---- second-round fixture: reporting-only user, cancelled and completed projects, a cancelled assignment (all for E2 / U6)
insert into admin.test_grant values ('00000000-0000-0000-0000-000000000007', 1, 'WFO_RPT_TIMESHEET', 'READ');
insert into wfo.wfo_project (project_id, organization_id, project_code, project_name, status) values
  ('00000000-0000-0000-0000-0000000000a4', 1, 'PC', 'Cancelled project', 'cancelled'),
  ('00000000-0000-0000-0000-0000000000a5', 1, 'PD', 'Completed project', 'completed');
insert into wfo.wfo_employee_project (organization_id, employee_id, project_id, start_date, end_date, status) values
  (1, 'e0000000-0000-0000-0000-000000000006', '00000000-0000-0000-0000-0000000000a4', '2026-01-01', null, 'active'),
  (1, 'e0000000-0000-0000-0000-000000000006', '00000000-0000-0000-0000-0000000000a5', '2026-01-01', '2026-12-31', 'completed'),
  (1, 'e0000000-0000-0000-0000-000000000006', '00000000-0000-0000-0000-0000000000a3', '2026-01-01', null, 'cancelled');

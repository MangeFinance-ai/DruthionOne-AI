-- DISPOSABLE LOCAL FIXTURE ONLY. Never run against a connected Supabase project.
-- Minimal stand-ins for the live objects WFO-012/01,02,06 touch, copied from the live catalog
-- (2026-10-01 read): wfo_employee_document columns, constraints and policies; storage policy
-- "employee manages own documents"; admin.application_* columns (no uniqueness constraints).
-- Caller identity is driven by session settings test.user / test.org.
create role authenticated nologin; create role anon nologin; create role service_role nologin bypassrls;
create schema admin; create schema wfo; create schema storage;
grant usage on schema admin, wfo, storage to authenticated, anon;

create table admin.organization (organization_id bigint primary key);
create table admin.app_user (user_id bigint primary key);
create table admin.application (application_id bigint primary key, application_code text);
create table admin.application_module (module_id bigint primary key, application_id bigint not null references admin.application,
  module_code varchar, module_name varchar, status boolean default true, display_order int default 0);
create table admin.application_interface (interface_id bigserial primary key, application_id bigint not null references admin.application,
  module_id bigint not null references admin.application_module, parent_interface_id bigint references admin.application_interface,
  interface_code varchar not null, interface_name varchar not null, interface_description varchar, interface_type text,
  route text check (route is null or char_length(route) <= 2000), component_key text, is_navigable boolean not null default true,
  display_order int not null default 0, status boolean not null default true, created_at timestamptz default now(), updated_at timestamptz default now());
create table admin.role_interface_privilege (interface_id bigint);
create table admin.test_grant (user_id bigint, organization_id bigint, code text, privilege text);
grant select on admin.test_grant to authenticated;

create function admin.fn_caller_user_id() returns bigint language sql stable as $$ select nullif(current_setting('test.user', true), '')::bigint $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(current_setting('test.org', true), '')::bigint $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select false $$;
create function admin.fn_has_interface_privilege_in_org(p_org bigint, p_codes text[], p_priv text) returns boolean
language sql stable security definer as $$
  select exists (select 1 from admin.test_grant g where g.user_id = admin.fn_caller_user_id() and g.organization_id = p_org
                 and g.code = any(p_codes) and g.privilege = p_priv) $$;
grant execute on all functions in schema admin to authenticated, anon;

insert into admin.organization values (1), (2);
insert into admin.app_user values (10), (11), (20), (21);
insert into admin.application values (5, 'WFO');
insert into admin.application_module (module_id, application_id, module_code, module_name) values (11, 5, 'WFO_PEOPLE', 'People'), (19, 5, 'WFO_SELF', 'My Workspace');

create table wfo.wfo_employee (organization_id bigint not null, employee_id uuid not null default gen_random_uuid(), app_user_id bigint,
  unique (organization_id, employee_id), primary key (employee_id));
grant select on wfo.wfo_employee to authenticated;
-- org 1: employee E1 (user 10), reviewer user 11. org 2: employee E2 (user 20), reviewer user 21.
insert into wfo.wfo_employee values (1, '11111111-1111-1111-1111-111111111111', 10), (2, '22222222-2222-2222-2222-222222222222', 20);

create table wfo.wfo_employee_document (
  employee_document_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization,
  employee_id uuid not null,
  document_type text not null,
  file_name text not null, storage_path text not null, uploaded_at timestamptz not null default now(),
  status boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user, updated_by bigint references admin.app_user,
  constraint wfo_employee_document_employee_fkey foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id),
  constraint wfo_employee_document_employee_type_key unique (employee_id, document_type),
  constraint wfo_employee_document_type_check check (document_type = any (array['short_resume','detailed_resume'])));
grant select, insert, update, delete on wfo.wfo_employee_document to authenticated;
alter table wfo.wfo_employee_document enable row level security;
create policy active_organization_only on wfo.wfo_employee_document as restrictive for all to authenticated
  using (organization_id is null or organization_id = (select admin.fn_caller_organization_id()))
  with check (organization_id is null or organization_id = (select admin.fn_caller_organization_id()));
create policy must_change_password_guard on wfo.wfo_employee_document as restrictive for all to authenticated
  using ((select admin.fn_session_must_change_password()) is not true) with check ((select admin.fn_session_must_change_password()) is not true);
create policy wfo_employee_document_self_insert on wfo.wfo_employee_document for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME'], 'CREATE') and exists (select 1 from wfo.wfo_employee e
    where e.organization_id = wfo_employee_document.organization_id and e.employee_id = wfo_employee_document.employee_id
    and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()));
create policy wfo_employee_document_self_update on wfo.wfo_employee_document for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME'], 'UPDATE') and exists (select 1 from wfo.wfo_employee e
    where e.organization_id = wfo_employee_document.organization_id and e.employee_id = wfo_employee_document.employee_id
    and e.app_user_id is not null and e.app_user_id = admin.fn_caller_user_id()))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME'], 'UPDATE'));
create policy wfo_employee_document_select on wfo.wfo_employee_document for select
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE'], 'READ'));
create policy wfo_employee_document_delete on wfo.wfo_employee_document for delete
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE'], 'DELETE'));

create table storage.objects (bucket_id text not null, name text not null, primary key (bucket_id, name), owner_note text);
create function storage.foldername(name text) returns text[] language sql immutable as $$
  select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'), 1) - 1] $$;
grant select, insert, update, delete on storage.objects to authenticated;
grant execute on function storage.foldername(text) to authenticated;
alter table storage.objects enable row level security;
create policy "employee manages own documents" on storage.objects
  using (bucket_id = 'employee-documents' and (storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1))
  with check (bucket_id = 'employee-documents' and (storage.foldername(name))[1] = (select e.employee_id::text from wfo.wfo_employee e where e.app_user_id = admin.fn_caller_user_id() limit 1));
-- an unrelated bucket policy, to prove 02 does not change it
create policy "public logos" on storage.objects using (bucket_id = 'application-logos') with check (bucket_id = 'application-logos');
-- stand-in for the live audit-stamp trigger used by 01 (behaviour irrelevant to these tests)
create function wfo.fn_wfo_operations_stamp_audit() returns trigger language plpgsql as $$ begin return new; end $$;

-- LOCAL DATABASE ONLY. A minimal stand-in for the live schema, just enough to execute payroll files 12-20b and their tests.
-- Column lists come from supabase/wfo-timesheets/discovery-output/discovery-all.csv (live, 2026-10-xx) and the live snapshots;
-- everything else is a stub, so a pass here proves the SQL runs and behaves as written, NOT that live matches (run each file's
-- VERIFY on live for that). Never run this against the live project.
create schema if not exists auth; create schema if not exists admin; create schema if not exists wfo;
create schema if not exists mfin; create schema if not exists supabase_migrations;
do $r$ begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
end $r$;

create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
create table supabase_migrations.schema_migrations (version text primary key, name text);

create table admin.application (application_id bigint primary key, application_code text, status boolean default true);
insert into admin.application values (2, 'ROOT'), (4, 'MFIN'), (5, 'WFO');
create table admin.application_module (module_id bigint primary key, application_id bigint, module_code text, display_order int, status boolean default true);
insert into admin.application_module values (7, 4, 'MFIN_DOCUMENTS', 60, true), (8, 4, 'MFIN_ADMINISTRATION', 70, true), (26, 4, 'MFIN_PAYROLL', 99, true), (19, 5, 'WFO_SELF', 10, true);
create table admin.application_interface (interface_id bigserial primary key, application_id bigint, module_id bigint, parent_interface_id bigint,
  interface_code text unique, interface_name text, interface_description text, status boolean default true, interface_type text, route text,
  component_key text, is_navigable boolean, display_order int);
insert into admin.application_interface (application_id, module_id, interface_code, interface_name, status, interface_type, route, is_navigable, display_order) values
  (5, 19, 'WFO_MY_PAYSLIPS', 'My Payslips', true, 'PAGE', '/wfo/payslips', true, 10),
  (2, null, 'USER_ROLES', 'User Roles', true, 'PAGE', '/a', true, 1), (2, null, 'ACCESS_ASSIGNMENTS', 'x', true, 'PAGE', '/b', true, 2),
  (2, null, 'ACCESS_USER_ASSIGNMENTS', 'x', true, 'PAGE', '/c', true, 3), (2, null, 'ACCESS_ROLE_PERMISSIONS', 'x', true, 'PAGE', '/d', true, 4);
create table admin.privilege (privilege_id bigserial primary key, privilege_code text unique, privilege_name text, privilege_description text, status boolean default true);
insert into admin.privilege (privilege_code, privilege_name) select c, c from unnest(array['FULL_ACCESS','CREATE','READ','UPDATE','DELETE','APPROVE','PUBLISH','DOWNLOAD','IMPORT']) c;
create table admin.role (role_id bigserial primary key, role_code text, role_name text, role_description text, organization_id bigint, application_id bigint, status boolean default true);
create table admin.role_application (role_id bigint, application_id bigint, status boolean default true);
create table admin.role_interface_privilege (role_id bigint, interface_id bigint, privilege_id bigint, effect text, status boolean default true, unique (role_id, interface_id, privilege_id));
create table admin.user_role (auth_user_id uuid, organization_id bigint, role_id bigint, interface_id bigint, status boolean default true);
create table admin.organization (organization_id bigint primary key, organization_code text, organization_name text, currency_code varchar, status boolean default true);
create table admin.organization_role (organization_id bigint, role_id bigint, status boolean default true);
insert into admin.role (role_code, role_name, application_id) values ('DTS_CORE_ADMIN','x',2),('ORG_ADMIN','x',2),('MFIN_ADMIN','x',4),('FINAD','x',4),('HRADMIN','x',5),
  ('EMPLOYEE','x',5),('ADMIN','x',2),('CREATE001','x',2),('ROLL001','x',2),('READ01','x',2);
insert into admin.role_application select role_id, 2 from admin.role where role_code in ('DTS_CORE_ADMIN','ORG_ADMIN','ADMIN','CREATE001','ROLL001','READ01');
insert into admin.role_application select role_id, 4 from admin.role where role_code in ('ORG_ADMIN','MFIN_ADMIN','FINAD');
insert into admin.role_application select role_id, 5 from admin.role where role_code in ('ORG_ADMIN','EMPLOYEE');
-- the four role screens: core admin, org admin, and the legacy roles hold them (the situation file 22 reviews)
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW' from admin.role r, admin.application_interface i, admin.privilege p
  where r.role_code in ('DTS_CORE_ADMIN','ORG_ADMIN','ADMIN','CREATE001','ROLL001','READ01') and i.interface_code in ('USER_ROLES','ACCESS_ASSIGNMENTS','ACCESS_USER_ASSIGNMENTS','ACCESS_ROLE_PERMISSIONS') and p.privilege_code = 'READ';
-- EMPLOYEE: READ + DOWNLOAD on WFO_MY_PAYSLIPS (live)
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW' from admin.role r, admin.application_interface i, admin.privilege p
  where r.role_code = 'EMPLOYEE' and i.interface_code = 'WFO_MY_PAYSLIPS' and p.privilege_code in ('READ','DOWNLOAD');

create function admin.fn_auth_user_is_active(p uuid) returns boolean language sql stable as $$ select true $$;
create function admin.fn_session_must_change_password() returns boolean language sql stable as $$ select coalesce(nullif(current_setting('app.must_change', true), ''), 'false')::boolean $$;
create function admin.fn_caller_organization_id() returns bigint language sql stable as $$ select nullif(current_setting('app.org', true), '')::bigint $$;
create function admin.fn_has_interface_privilege_in_org(p_organization_id bigint, p_interface_codes text[], p_privilege_code text default 'READ') returns boolean language sql stable as $$
  select exists (select 1 from admin.user_role ur
    join admin.role_interface_privilege rip on rip.role_id = ur.role_id and rip.status and rip.effect = 'ALLOW'
    join admin.application_interface ai on ai.interface_id = rip.interface_id
    join admin.privilege p on p.privilege_id = rip.privilege_id
    where ur.auth_user_id = auth.uid() and ur.organization_id = p_organization_id and ur.status
      and ai.interface_code = any (p_interface_codes) and p.privilege_code = p_privilege_code) $$;

-- wfo (columns and CHECKs from the live discovery)
create table wfo.wfo_employee (employee_id uuid primary key default gen_random_uuid(), organization_id bigint not null, first_name text not null, last_name text not null,
  employment_status text not null default 'active', employee_number text not null, auth_user_id uuid);
create function wfo.fn_current_employee_id() returns uuid language sql stable as $$ select employee_id from wfo.wfo_employee where auth_user_id = auth.uid() limit 1 $$;
create table wfo.wfo_employee_compensation (employee_compensation_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null references wfo.wfo_employee,
  compensation_type text not null default 'base_salary', amount numeric not null, currency_code text not null default 'USD', effective_from date not null, effective_to date, change_reason text,
  status boolean not null default true, created_at timestamptz not null default now(), updated_at timestamptz not null default now(), created_by bigint, updated_by bigint, created_by_auth_user_id uuid, updated_by_auth_user_id uuid,
  constraint wfo_employee_compensation_amount_positive check (amount >= 0), constraint wfo_employee_compensation_effective_order check (effective_to is null or effective_to >= effective_from));
create table wfo.wfo_payroll_component_config (config_id uuid primary key default gen_random_uuid(), organization_id bigint not null, legal_entity_id bigint, component_category text not null,
  component_type text not null, component_label text not null, description text, calculation_method text not null default 'fixed', percentage numeric, fixed_amount numeric, borne_by text,
  is_statutory boolean not null default false, statutory_code text, effective_from date not null default current_date, effective_to date, is_active boolean not null default true, display_order int default 0,
  created_by uuid, updated_by uuid, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_payroll_component_config_borne_by_check check (borne_by = any (array['employee','employer','both',null])),
  constraint wfo_payroll_component_config_calculation_method_check check (calculation_method = any (array['fixed','percentage_of_basic','percentage_of_gross','slab','manual'])),
  constraint wfo_payroll_component_config_component_category_check check (component_category = any (array['earning','deduction'])));
create table wfo.wfo_payroll_run (run_id uuid primary key default gen_random_uuid(), organization_id bigint not null, period_start date not null, period_end date not null,
  status text not null default 'draft', currency_code char(3) not null default 'USD', total_gross numeric, total_deductions numeric, total_net numeric, employee_count int, notes text,
  run_by_auth_user_id uuid, approved_by_auth_user_id uuid, approved_at timestamptz, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  legal_entity_id bigint, payroll_month date, published_at timestamptz, published_by_auth_user_id uuid,
  constraint wfo_payroll_run_status_check check (status = any (array['draft','processing','processed','paid','cancelled'])));
create table wfo.wfo_payslip (payslip_id uuid primary key default gen_random_uuid(), organization_id bigint not null, employee_id uuid not null references wfo.wfo_employee,
  run_id uuid references wfo.wfo_payroll_run, period_start date not null, period_end date not null, currency_code char(3) not null default 'USD', gross_pay numeric, total_deductions numeric, net_pay numeric,
  earnings_breakdown jsonb, deductions_breakdown jsonb, document_url text, document_signed_url text, status text not null default 'draft', generated_at timestamptz, sent_at timestamptz,
  created_at timestamptz not null default now(), legal_entity_id bigint, approved_by_auth_user_id uuid, approved_at timestamptz, published_at timestamptz, published_by_auth_user_id uuid,
  snapshot_json jsonb, gross_pay_inr numeric, total_deductions_inr numeric, net_pay_inr numeric,
  constraint wfo_payslip_status_check check (status = any (array['draft','approved','published'])));
create table wfo.wfo_payslip_earning (earning_id uuid primary key default gen_random_uuid(), payslip_id uuid not null references wfo.wfo_payslip on delete cascade, organization_id bigint not null,
  config_id uuid references wfo.wfo_payroll_component_config, earning_type text not null, component_label text not null, description text, calculation_method text not null default 'manual',
  base_amount numeric, percentage numeric, amount numeric not null, currency_code char(3) not null default 'INR', source text not null default 'auto', display_order int default 0, is_locked boolean not null default false,
  created_by uuid, updated_by uuid, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_payslip_earning_calculation_method_check check (calculation_method = any (array['fixed','percentage_of_basic','percentage_of_gross','manual'])),
  constraint wfo_payslip_earning_earning_type_check check (earning_type = any (array['basic','hra','allowance','bonus','other'])),
  constraint wfo_payslip_earning_source_check check (source = any (array['auto','manual'])));
create table wfo.wfo_payslip_deduction (deduction_id uuid primary key default gen_random_uuid(), payslip_id uuid not null references wfo.wfo_payslip on delete cascade, organization_id bigint not null,
  config_id uuid references wfo.wfo_payroll_component_config, deduction_type text not null, component_label text not null, description text, calculation_method text not null default 'manual',
  base_amount numeric, percentage numeric, amount numeric not null, currency_code char(3) not null default 'INR', borne_by text not null default 'employee', show_on_payslip boolean not null default true,
  is_statutory boolean not null default false, statutory_code text, source text not null default 'auto', display_order int default 0, is_locked boolean not null default false,
  created_by uuid, updated_by uuid, created_at timestamptz not null default now(), updated_at timestamptz not null default now(),
  constraint wfo_payslip_deduction_borne_by_check check (borne_by = any (array['employee','employer'])),
  constraint wfo_payslip_deduction_calculation_method_check check (calculation_method = any (array['fixed','percentage_of_basic','percentage_of_gross','slab','manual'])),
  constraint wfo_payslip_deduction_deduction_type_check check (deduction_type = any (array['pf_employee','pf_employer','pt','tds','advance','loan','other'])),
  constraint wfo_payslip_deduction_source_check check (source = any (array['auto','manual'])));
-- the live lock: line writes are refused once the parent payslip is published (behaviour per the live notes; body not read by this build)
create function wfo.check_payslip_lock() returns trigger language plpgsql as $$
declare v_status text; v_id uuid := coalesce(new.payslip_id, old.payslip_id);
begin
  select status into v_status from wfo.wfo_payslip where payslip_id = v_id;
  if v_status = 'published' then raise exception 'Payslip lines are locked once published.'; end if;
  return coalesce(new, old);
end $$;
create trigger trg_lock_payslip_earning before insert or update or delete on wfo.wfo_payslip_earning for each row execute function wfo.check_payslip_lock();
create trigger trg_lock_payslip_deduction before insert or update or delete on wfo.wfo_payslip_deduction for each row execute function wfo.check_payslip_lock();

-- mfin (the live invoice_template shape, with the old layout check and the old default index)
create table mfin.legal_entity (id uuid primary key, organization_id bigint not null, legal_name text, country_id bigint);
create table mfin.invoice_template (id uuid primary key default gen_random_uuid(), organization_id bigint not null, legal_entity_id uuid not null references mfin.legal_entity(id),
  template_code text not null, template_name text not null, layout_code text not null default 'CLASSIC', issuer_display_name text, issuer_address_lines text[], logo_path text, footer_text text,
  field_options jsonb not null default '{}'::jsonb, is_default boolean not null default false, status text not null default 'ACTIVE', created_at timestamptz not null default now(), created_by uuid,
  updated_at timestamptz not null default now(), updated_by uuid, unique (organization_id, legal_entity_id, template_code),
  constraint invoice_template_layout_code_check check (layout_code = 'CLASSIC'),
  constraint invoice_template_status_check check (status in ('ACTIVE','ARCHIVED')),
  constraint invoice_template_field_options_object check (jsonb_typeof(field_options) = 'object'),
  constraint invoice_template_address_max check (coalesce(array_length(issuer_address_lines, 1), 0) <= 6));
create unique index ux_invoice_template_default on mfin.invoice_template (legal_entity_id) where is_default and status = 'ACTIVE';
alter table mfin.invoice_template enable row level security;

-- THE LIVE GRANT VALIDATOR (migration 20260930353000, admin.fn_is_valid_role_interface body verbatim, and the live trigger
-- trg_validate_role_interface_privilege, which checks only ACTIVE ALLOW rows, per C16-5's notes). Created LAST so the stub's own seed rows above
-- are not judged. It is what refused the ORG_ADMIN payroll grant on production: a role may hold only screens of its OWN application.
create function admin.fn_is_valid_role_interface(p_role_id bigint, p_interface_id bigint) returns boolean language sql stable security definer set search_path to 'admin', 'pg_temp' as $f$
  select p_role_id is not null and p_interface_id is not null and exists (
    select 1 from admin.role r
    join admin.application_interface ai on ai.interface_id = p_interface_id and ai.status = true
    join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status = true
    join admin.application a on a.application_id = ai.application_id and a.status = true
    where r.role_id = p_role_id and r.status = true and ai.application_id = r.application_id
      and (r.organization_id is null or (r.organization_id is not null
            and exists (select 1 from admin.role_application ra where ra.role_id = r.role_id and ra.application_id = ai.application_id and ra.status = true)))) $f$;
create function admin.fn_validate_role_interface_privilege() returns trigger language plpgsql as $f$
begin
  if new.status is true and new.effect = 'ALLOW' and not admin.fn_is_valid_role_interface(new.role_id, new.interface_id) then
    raise exception 'Interface % cannot be granted to role %.', new.interface_id, new.role_id using errcode = '23514';
  end if;
  return new;
end $f$;
create trigger trg_validate_role_interface_privilege before insert or update on admin.role_interface_privilege
  for each row execute function admin.fn_validate_role_interface_privilege();

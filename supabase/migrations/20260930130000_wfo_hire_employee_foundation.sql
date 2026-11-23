-- Druthion One -- WFO Design Lock D-9 compliance pass. NO table is renamed or recreated; every
-- wfo.wfo_* table keeps its live name and data, per D-9 (see docs/WFO-DESIGN-LOCK-CHANGELOG.md).
--
-- PART 1 fixes a real, self-introduced regression found while auditing for this pass: the
-- 20260930120000 migration renamed application_interface.interface_code 'WFO_RESOURCES' ->
-- 'WFO_HR_EMPLOYEE' in place, but 25 RLS policies across 8 wfo_employee_* tables still named the
-- OLD code in their already-compiled USING/WITH CHECK text (the same class of defect
-- 20260930110300 fixed for Departments/Jobs/Skills -- missed here because this table family
-- wasn't touched by that pass). Since no interface anywhere has carried the code 'WFO_RESOURCES'
-- since that rename, every one of these policies has returned false for every caller who is not
-- Platform Root ever since -- i.e. Employee create/read/update/delete has been silently broken
-- for ordinary users, which is very likely the true cause behind "Employee creation is broken".
--
-- Schema: wfo (+ new admin.application_interface rows, metadata only).
-- Reversible: supabase/rollbacks/20260930130000_wfo_hire_employee_foundation_rollback.sql

begin;

set local check_function_bodies = off;

-- ══════════════════════════════════════════════════════════════════════
-- PART 1 -- fix the WFO_RESOURCES -> WFO_HR_EMPLOYEE RLS regression
-- ══════════════════════════════════════════════════════════════════════

drop policy if exists wfo_employee_resources_select on wfo.wfo_employee;
create policy wfo_employee_resources_select on wfo.wfo_employee
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_insert on wfo.wfo_employee;
create policy wfo_employee_insert on wfo.wfo_employee
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'CREATE'));
drop policy if exists wfo_employee_update on wfo.wfo_employee;
create policy wfo_employee_update on wfo.wfo_employee
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));
drop policy if exists wfo_employee_delete on wfo.wfo_employee;
create policy wfo_employee_delete on wfo.wfo_employee
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'DELETE'));

drop policy if exists wfo_employee_job_history_select on wfo.wfo_employee_job_history;
create policy wfo_employee_job_history_select on wfo.wfo_employee_job_history
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_job_history_update on wfo.wfo_employee_job_history;
create policy wfo_employee_job_history_update on wfo.wfo_employee_job_history
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));

drop policy if exists wfo_employee_manager_history_select on wfo.wfo_employee_manager_history;
create policy wfo_employee_manager_history_select on wfo.wfo_employee_manager_history
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_manager_history_update on wfo.wfo_employee_manager_history;
create policy wfo_employee_manager_history_update on wfo.wfo_employee_manager_history
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));

drop policy if exists wfo_employee_project_select on wfo.wfo_employee_project;
create policy wfo_employee_project_select on wfo.wfo_employee_project
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_project_insert on wfo.wfo_employee_project;
create policy wfo_employee_project_insert on wfo.wfo_employee_project
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'CREATE'));
drop policy if exists wfo_employee_project_update on wfo.wfo_employee_project;
create policy wfo_employee_project_update on wfo.wfo_employee_project
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));
drop policy if exists wfo_employee_project_delete on wfo.wfo_employee_project;
create policy wfo_employee_project_delete on wfo.wfo_employee_project
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'DELETE'));

drop policy if exists wfo_employee_skill_select on wfo.wfo_employee_skill;
create policy wfo_employee_skill_select on wfo.wfo_employee_skill
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_skill_insert on wfo.wfo_employee_skill;
create policy wfo_employee_skill_insert on wfo.wfo_employee_skill
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'CREATE'));
drop policy if exists wfo_employee_skill_update on wfo.wfo_employee_skill;
create policy wfo_employee_skill_update on wfo.wfo_employee_skill
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));
drop policy if exists wfo_employee_skill_delete on wfo.wfo_employee_skill;
create policy wfo_employee_skill_delete on wfo.wfo_employee_skill
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'DELETE'));

drop policy if exists wfo_employee_document_select on wfo.wfo_employee_document;
create policy wfo_employee_document_select on wfo.wfo_employee_document
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_document_delete on wfo.wfo_employee_document;
create policy wfo_employee_document_delete on wfo.wfo_employee_document
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'DELETE'));

drop policy if exists wfo_employee_personal_select on wfo.wfo_employee_personal;
create policy wfo_employee_personal_select on wfo.wfo_employee_personal
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_personal_insert on wfo.wfo_employee_personal;
create policy wfo_employee_personal_insert on wfo.wfo_employee_personal
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'CREATE'));
drop policy if exists wfo_employee_personal_update on wfo.wfo_employee_personal;
create policy wfo_employee_personal_update on wfo.wfo_employee_personal
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));
drop policy if exists wfo_employee_personal_delete on wfo.wfo_employee_personal;
create policy wfo_employee_personal_delete on wfo.wfo_employee_personal
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'DELETE'));

drop policy if exists wfo_employee_certification_select on wfo.wfo_employee_certification;
create policy wfo_employee_certification_select on wfo.wfo_employee_certification
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'READ'));
drop policy if exists wfo_employee_certification_self_insert on wfo.wfo_employee_certification;
create policy wfo_employee_certification_self_insert on wfo.wfo_employee_certification
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'CREATE'));
drop policy if exists wfo_employee_certification_self_update on wfo.wfo_employee_certification;
create policy wfo_employee_certification_self_update on wfo.wfo_employee_certification
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'UPDATE'));
drop policy if exists wfo_employee_certification_delete on wfo.wfo_employee_certification;
create policy wfo_employee_certification_delete on wfo.wfo_employee_certification
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMPLOYEE']::text[], 'DELETE'));

do $$
begin
  if exists (
    select 1 from pg_policy p join pg_class c on c.oid = p.polrelid join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'wfo'
      and (pg_get_expr(p.polqual, p.polrelid) ilike '%WFO_RESOURCES%' or pg_get_expr(p.polwithcheck, p.polrelid) ilike '%WFO_RESOURCES%')
  ) then
    raise exception 'POST-CONDITION FAILED: a wfo.* policy still references the retired WFO_RESOURCES code.';
  end if;
end $$;

-- ══════════════════════════════════════════════════════════════════════
-- PART 2 -- close the same-organization gap in the existing linkage guard.
-- fn_wfo_employee_validate_linkage already rejected an inactive department/job and a manager
-- cycle; it never checked that department_id/job_id/manager_employee_id belong to the SAME
-- organization as the employee. Evolved in place (same trigger, same firing points) rather than
-- duplicating the check inside fn_hire_employee, so every insert/update path is protected, not
-- just the new function.
-- ══════════════════════════════════════════════════════════════════════

create or replace function wfo.fn_wfo_employee_validate_linkage()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
declare
  v_active boolean;
  v_org    bigint;
  v_cursor uuid;
  v_depth  integer := 0;
begin
  if new.department_id is not null
     and (tg_op = 'INSERT' or new.department_id is distinct from old.department_id) then
    select d.status, d.organization_id into v_active, v_org from wfo.wfo_department d where d.department_id = new.department_id;
    if v_org is null or v_org is distinct from new.organization_id then
      raise exception 'Department % does not belong to organization %.', new.department_id, new.organization_id
        using errcode = '23514';
    end if;
    if v_active is false then
      raise exception 'Department % is inactive and cannot receive new assignments.', new.department_id
        using errcode = '23514';
    end if;
  end if;

  if new.job_id is not null
     and (tg_op = 'INSERT' or new.job_id is distinct from old.job_id) then
    select j.status, j.organization_id into v_active, v_org from wfo.wfo_job j where j.job_id = new.job_id;
    if v_org is null or v_org is distinct from new.organization_id then
      raise exception 'Job % does not belong to organization %.', new.job_id, new.organization_id
        using errcode = '23514';
    end if;
    if v_active is false then
      raise exception 'Job % is inactive and cannot receive new assignments.', new.job_id
        using errcode = '23514';
    end if;
  end if;

  if new.manager_employee_id is not null
     and (tg_op = 'INSERT' or new.manager_employee_id is distinct from old.manager_employee_id) then
    select e.organization_id into v_org from wfo.wfo_employee e where e.employee_id = new.manager_employee_id;
    if v_org is null or v_org is distinct from new.organization_id then
      raise exception 'Manager % does not belong to organization %.', new.manager_employee_id, new.organization_id
        using errcode = '23514';
    end if;

    -- Serialize manager changes within the organization BEFORE reading any chain.
    perform pg_advisory_xact_lock(hashtextextended('wfo.wfo_employee.manager:' || new.organization_id::text, 0));

    v_cursor := new.manager_employee_id;
    v_depth := 0;
    while v_cursor is not null loop
      if v_cursor = new.employee_id then
        raise exception 'Manager cycle refused: employee % would end up managing themselves through the chain.', new.employee_id
          using errcode = '23514';
      end if;
      v_depth := v_depth + 1;
      if v_depth > 1000 then
        raise exception 'Manager chain above % is deeper than 1000 levels; refusing (existing data may already contain a cycle).', new.employee_id
          using errcode = '23514';
      end if;
      select e.manager_employee_id into v_cursor from wfo.wfo_employee e where e.employee_id = v_cursor;
    end loop;
  end if;

  return new;
end;
$function$;

-- ══════════════════════════════════════════════════════════════════════
-- PART 3 -- evolve wfo.wfo_employee in place. Every column the Design Lock's Employee form
-- needs and the live table doesn't already have, under its existing name where one already
-- exists (title already covers "job title override", app_user_id already covers user_id).
-- ══════════════════════════════════════════════════════════════════════

alter table wfo.wfo_employee
  add column if not exists middle_name text,
  add column if not exists preferred_name text,
  add column if not exists work_phone text,
  add column if not exists work_location text,
  add column if not exists hire_date date,
  add column if not exists last_working_date date;

-- ══════════════════════════════════════════════════════════════════════
-- PART 4 -- new P1 tables, D-9 compliant names only (wfo.wfo_<entity>). Both confirmed absent
-- from the live schema before this migration. Compensation and pay bands stay off the base
-- employee/job tables per the locked "sensitive data lives in its own table" rule.
-- ══════════════════════════════════════════════════════════════════════

create table if not exists wfo.wfo_employee_compensation (
  employee_compensation_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  employee_id uuid not null references wfo.wfo_employee(employee_id),
  compensation_type text not null default 'base_salary',
  amount numeric(14,2) not null,
  currency_code text not null default 'USD',
  effective_from date not null,
  effective_to date,
  change_reason text,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id),
  updated_by bigint references admin.app_user(user_id),
  constraint wfo_employee_compensation_amount_positive check (amount >= 0),
  constraint wfo_employee_compensation_effective_order check (effective_to is null or effective_to >= effective_from)
);
create index if not exists wfo_employee_compensation_employee_idx on wfo.wfo_employee_compensation(employee_id, effective_from desc);

create table if not exists wfo.wfo_job_pay_band (
  job_pay_band_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id),
  job_id uuid not null references wfo.wfo_job(job_id),
  band_code text not null,
  min_amount numeric(14,2) not null,
  max_amount numeric(14,2) not null,
  currency_code text not null default 'USD',
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id),
  updated_by bigint references admin.app_user(user_id),
  constraint wfo_job_pay_band_range check (max_amount >= min_amount)
);
create unique index if not exists wfo_job_pay_band_job_code_key on wfo.wfo_job_pay_band(job_id, upper(band_code));

alter table wfo.wfo_employee_compensation enable row level security;
alter table wfo.wfo_job_pay_band enable row level security;

-- Reuses the existing generic stamp-audit trigger (already parametrized via tg_argv for
-- immutable columns) rather than writing a near-identical function per new table.
create trigger wfo_employee_compensation_stamp_audit before insert or update on wfo.wfo_employee_compensation
  for each row execute function wfo.fn_wfo_employee_personal_stamp_audit('employee_id');
create trigger wfo_job_pay_band_stamp_audit before insert or update on wfo.wfo_job_pay_band
  for each row execute function wfo.fn_wfo_employee_personal_stamp_audit('job_id');

-- ══════════════════════════════════════════════════════════════════════
-- PART 5 -- Employee 360 tab interfaces, as TABs under the existing WFO_HR_EMPLOYEE PAGE (same
-- non-navigable-TAB pattern already live for My Profile's WFO_MY_* children). Compensation gets
-- its own interface so it can be withheld from HR Specialist while HR Admin keeps it, per the
-- locked "do not show compensation just because Employees is editable" rule.
-- ══════════════════════════════════════════════════════════════════════

do $$
declare
  v_application_id bigint;
  v_module_id bigint;
  v_parent_id bigint;
begin
  select application_id into v_application_id from admin.application where application_code = 'WFO';
  select interface_id, module_id into v_parent_id, v_module_id from admin.application_interface where interface_code = 'WFO_HR_EMPLOYEE';

  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, is_navigable, display_order)
  select v_application_id, v_module_id, v_parent_id, code, name, 'TAB', false, ord
  from (values
    ('WFO_HR_EMP_PERSONAL', 'Personal & Identity', 10),
    ('WFO_HR_EMP_CONTACT', 'Contacts & Addresses', 20),
    ('WFO_HR_EMP_HISTORY', 'Job & Reporting History', 30),
    ('WFO_HR_EMP_COMPENSATION', 'Compensation', 40),
    ('WFO_HR_EMP_SKILL', 'Skills', 50),
    ('WFO_HR_EMP_LOGIN', 'Login & Access', 60)
  ) as v(code, name, ord)
  where not exists (select 1 from admin.application_interface where interface_code = v.code);

  -- Same additive grant shape as every prior pass: only ADMIN/PLATFORM_ADMINISTRATOR currently
  -- hold any WFO grant at all, each with full CRUD on every existing WFO interface.
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW', true
  from admin.application_interface i
  cross join (select role_id from admin.role where role_code in ('ADMIN', 'PLATFORM_ADMINISTRATOR')) r
  cross join (select privilege_id from admin.privilege where privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')) p
  where i.interface_code in ('WFO_HR_EMP_PERSONAL', 'WFO_HR_EMP_CONTACT', 'WFO_HR_EMP_HISTORY', 'WFO_HR_EMP_COMPENSATION', 'WFO_HR_EMP_SKILL', 'WFO_HR_EMP_LOGIN')
    and not exists (select 1 from admin.role_interface_privilege rip where rip.role_id = r.role_id and rip.interface_id = i.interface_id and rip.privilege_id = p.privilege_id);
end $$;

create policy wfo_employee_compensation_select on wfo.wfo_employee_compensation
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'READ'));
create policy wfo_employee_compensation_insert on wfo.wfo_employee_compensation
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE'));
create policy wfo_employee_compensation_update on wfo.wfo_employee_compensation
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'UPDATE'));
create policy wfo_employee_compensation_delete on wfo.wfo_employee_compensation
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_HR_EMP_COMPENSATION']::text[], 'DELETE'));

-- Pay bands are job configuration, gated the same way Job itself is -- there is no separate
-- "compensation structure" interface in the lock's P1 list, and creating one for a single table
-- with no screen yet would be scope this pass doesn't need.
create policy wfo_job_pay_band_select on wfo.wfo_job_pay_band
  for select using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'READ'));
create policy wfo_job_pay_band_insert on wfo.wfo_job_pay_band
  for insert with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'CREATE'));
create policy wfo_job_pay_band_update on wfo.wfo_job_pay_band
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'UPDATE'));
create policy wfo_job_pay_band_delete on wfo.wfo_job_pay_band
  for delete using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_CFG_JOB']::text[], 'DELETE'));

-- ══════════════════════════════════════════════════════════════════════
-- PART 6 -- functions. All operate on the live wfo_* physical tables; none rename anything.
-- ══════════════════════════════════════════════════════════════════════

create or replace function wfo.fn_current_employee_id()
returns uuid
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select e.employee_id
  from wfo.wfo_employee e
  where e.app_user_id = admin.fn_caller_user_id()
    and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated'
  order by e.created_at desc
  limit 1;
$function$;

/**
 * The single transaction Employee creation goes through. Never called with organization_id from
 * the browser -- always admin.fn_caller_organization_id(). Department/job/manager same-org and
 * manager-cycle checks are enforced by wfo.fn_wfo_employee_validate_linkage on the wfo_employee
 * insert itself (Part 2 above), not duplicated here. employee_number is assigned by the existing
 * wfo.fn_wfo_employee_assign_number BEFORE INSERT trigger -- this function never supplies one.
 * Personal/contact/address/compensation child rows are only written when BOTH the payload
 * supplies them AND the caller holds CREATE on that domain's own interface -- never widened by
 * this function acting as SECURITY DEFINER.
 */
create or replace function wfo.fn_hire_employee(p_payload jsonb)
returns uuid
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_personal jsonb := p_payload -> 'personal';
  v_contact jsonb := p_payload -> 'contact';
  v_address jsonb := p_payload -> 'address';
  v_compensation jsonb := p_payload -> 'compensation';
begin
  if v_org is null then
    raise exception 'No active organization for this session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'CREATE') then
    raise exception 'Not authorized to create an employee in this organization.' using errcode = '42501';
  end if;
  if coalesce(p_payload ->> 'first_name', '') = '' or coalesce(p_payload ->> 'last_name', '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'work_email', '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(p_payload ->> 'hire_date', '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;

  insert into wfo.wfo_employee (
    organization_id, first_name, middle_name, last_name, preferred_name, work_email, work_phone,
    title, department_id, job_id, manager_employee_id, employment_type, employment_status,
    hire_date, last_working_date, work_location, previous_employee_id
  ) values (
    v_org,
    p_payload ->> 'first_name', p_payload ->> 'middle_name', p_payload ->> 'last_name', p_payload ->> 'preferred_name',
    p_payload ->> 'work_email', p_payload ->> 'work_phone',
    p_payload ->> 'title',
    nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, nullif(p_payload ->> 'manager_employee_id', '')::uuid,
    coalesce(p_payload ->> 'employment_type', 'employee'), coalesce(p_payload ->> 'employee_status', 'active'),
    (p_payload ->> 'hire_date')::date, nullif(p_payload ->> 'last_working_date', '')::date, p_payload ->> 'work_location',
    nullif(p_payload ->> 'previous_employee_id', '')::uuid
  ) returning employee_id into v_employee_id;

  -- First job/manager history rows -- effective from hire date, mirroring what
  -- fn_wfo_employee_sync_history does for a later CHANGE, but this is the employee's creation.
  if nullif(p_payload ->> 'department_id', '') is not null or nullif(p_payload ->> 'job_id', '') is not null then
    insert into wfo.wfo_employee_job_history (organization_id, employee_id, department_id, job_id, effective_from, change_reason)
    values (v_org, v_employee_id, nullif(p_payload ->> 'department_id', '')::uuid, nullif(p_payload ->> 'job_id', '')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;
  if nullif(p_payload ->> 'manager_employee_id', '') is not null then
    insert into wfo.wfo_employee_manager_history (organization_id, employee_id, manager_employee_id, effective_from, change_reason)
    values (v_org, v_employee_id, (p_payload ->> 'manager_employee_id')::uuid, (p_payload ->> 'hire_date')::date, 'hire');
  end if;

  if v_personal is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_PERSONAL']::text[], 'CREATE') then
    insert into wfo.wfo_employee_personal (organization_id, employee_id, date_of_birth, gender, marital_status, nationality, personal_email, personal_phone)
    values (v_org, v_employee_id, nullif(v_personal ->> 'date_of_birth', '')::date, v_personal ->> 'gender', v_personal ->> 'marital_status', v_personal ->> 'nationality', v_personal ->> 'personal_email', v_personal ->> 'personal_phone');
  end if;

  if v_contact is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary)
    values (v_org, v_employee_id, coalesce(v_contact ->> 'contact_type', 'phone'), coalesce(v_contact ->> 'contact_usage', 'personal'), v_contact ->> 'contact_value', true);
  end if;

  if v_address is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
    insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, address_line2, city_name, state_id, postal_code, country_id, is_primary)
    values (v_org, v_employee_id, coalesce(v_address ->> 'address_type', 'home'), v_address ->> 'address_line1', v_address ->> 'address_line2', v_address ->> 'city_name', nullif(v_address ->> 'state_id', '')::bigint, v_address ->> 'postal_code', nullif(v_address ->> 'country_id', '')::bigint, true);
  end if;

  if v_compensation is not null and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_COMPENSATION']::text[], 'CREATE') then
    insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason)
    values (v_org, v_employee_id, coalesce(v_compensation ->> 'compensation_type', 'base_salary'), (v_compensation ->> 'amount')::numeric, coalesce(v_compensation ->> 'currency_code', 'USD'), (p_payload ->> 'hire_date')::date, 'hire');
  end if;

  return v_employee_id;
end;
$function$;

/**
 * Wraps the EXISTING admin provisioning entry point (admin.fn_submit_user_creation_request) --
 * never inserts into admin.app_user/user_role/user_organization directly. The employee's own
 * name/work email seed the request; personal_email falls back to work_email since
 * user_creation_request.personal_email is NOT NULL and an employee is not required to have a
 * personal email on file yet.
 */
create or replace function wfo.fn_request_employee_login(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
returns bigint
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee wfo.wfo_employee%rowtype;
  v_request_id bigint;
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'CREATE') then
    raise exception 'Not authorized to request a login for this employee.' using errcode = '42501';
  end if;
  select * into v_employee from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org;
  if not found then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if v_employee.app_user_id is not null then
    raise exception 'This employee already has a linked login.' using errcode = '23514';
  end if;

  select admin.fn_submit_user_creation_request(
    v_org, p_application_id, p_role_id,
    v_employee.first_name, v_employee.last_name, trim(v_employee.first_name || ' ' || v_employee.last_name),
    coalesce(v_employee.work_email, ''), v_employee.work_email, v_employee.work_phone, null,
    null, v_employee.hire_date
  ) into v_request_id;

  return v_request_id;
end;
$function$;

/**
 * Links an EXISTING admin.app_user to an employee. Rejects a user outside this organization
 * (via admin.user_organization) and a user already linked to another current employee -- the
 * latter is additionally enforced by the existing wfo_employee_one_current_per_org_user partial
 * unique index, so a race is caught at the constraint level even if this check is bypassed.
 */
create or replace function wfo.fn_link_employee_login(p_employee_id uuid, p_user_id bigint)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'Not authorized to link a login for this employee.' using errcode = '42501';
  end if;
  if not exists (select 1 from wfo.wfo_employee where employee_id = p_employee_id and organization_id = v_org) then
    raise exception 'Employee % not found in this organization.', p_employee_id using errcode = 'P0002';
  end if;
  if not exists (select 1 from admin.user_organization uo where uo.user_id = p_user_id and uo.organization_id = v_org and uo.status) then
    raise exception 'That login does not belong to this organization.' using errcode = '42501';
  end if;
  if exists (select 1 from wfo.wfo_employee where app_user_id = p_user_id and organization_id = v_org and employment_status <> 'terminated' and employee_id <> p_employee_id) then
    raise exception 'That login is already linked to another active employee.' using errcode = '23505';
  end if;

  update wfo.wfo_employee set app_user_id = p_user_id where employee_id = p_employee_id and organization_id = v_org;
end;
$function$;

grant execute on function wfo.fn_current_employee_id() to authenticated;
grant execute on function wfo.fn_hire_employee(jsonb) to authenticated;
grant execute on function wfo.fn_request_employee_login(uuid, bigint, bigint) to authenticated;
grant execute on function wfo.fn_link_employee_login(uuid, bigint) to authenticated;

commit;

notify pgrst, 'reload schema';

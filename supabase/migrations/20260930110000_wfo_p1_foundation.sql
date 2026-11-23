-- Druthion One -- WFO P1 foundation: HR Settings (Departments/Jobs/Skills), Employee
-- creation/linking, My Profile self-service.
--
-- ============================================================================
-- WHY EACH PART EXISTS -- inspected live against ftvphmlllttgtpmmgzvp, not assumed.
-- ============================================================================
-- The wfo schema is NOT empty and NOT at the Design Lock Guide's "8 empty tables" baseline.
-- 18 tables already exist, already renamed off the wfo_* draft names onto wfo_department /
-- wfo_job / wfo_skill / wfo_employee / wfo_employee_* -- but WITH the wfo_ prefix still on the
-- table identifier itself (wfo.wfo_department, not wfo.department), and already carry real RLS,
-- real triggers (job/manager history sync, employee numbering, manager-cycle guard, same-org
-- guards) and real FKs. None of that is touched here except where this prompt names a genuinely
-- missing piece. Every ALTER/CREATE below was checked against information_schema and
-- pg_constraint first.
--
-- ⚠️ NAMING VARIANCE, FLAGGED, NOT SILENTLY RESOLVED. This prompt refers to "wfo.employee",
--    "wfo.department" (no prefix) throughout, and to a "user_id" column. Live reality: the
--    tables are wfo.wfo_department / wfo.wfo_job / wfo.wfo_skill / wfo.wfo_employee /
--    wfo.wfo_employee_skill etc., and the login-link column on wfo_employee is already named
--    app_user_id bigint -> admin.app_user(user_id) -- correct type, already FK'd, just not named
--    "user_id". Renaming 10+ tables and a live FK column is a repo-wide, high-risk operation this
--    "first foundation slice" prompt does not ask for and "do not recreate existing tables" does
--    not license. This migration reuses the live names exactly as they are and reports the
--    variance in the change log for a decision, per "if the implementation needs a design change,
--    update the design/change log."
--
-- Schema: wfo. Reversible:
--   supabase/rollbacks/20260930110000_wfo_p1_foundation_rollback.sql

begin;

set local check_function_bodies = off;

-- ============================================================================
-- PART 0 -- Preflight. Every object this migration touches must already exist in the shape
-- assumed above, or the migration refuses rather than guessing.
-- ============================================================================
do $$
begin
  if to_regclass('wfo.wfo_department') is null then raise exception 'wfo.wfo_department is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_job') is null then raise exception 'wfo.wfo_job is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_skill') is null then raise exception 'wfo.wfo_skill is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_employee') is null then raise exception 'wfo.wfo_employee is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_employee_skill') is null then raise exception 'wfo.wfo_employee_skill is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_employee_contact') is null then raise exception 'wfo.wfo_employee_contact is missing. Nothing was changed.'; end if;
  if to_regclass('wfo.wfo_employee_address') is null then raise exception 'wfo.wfo_employee_address is missing. Nothing was changed.'; end if;
  if not exists (select 1 from information_schema.columns where table_schema='wfo' and table_name='wfo_employee' and column_name='app_user_id') then
    raise exception 'wfo.wfo_employee.app_user_id is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.routines where routine_schema='admin' and routine_name='fn_has_interface_privilege_in_org') then
    raise exception 'admin.fn_has_interface_privilege_in_org is missing. Nothing was changed.';
  end if;
  if not exists (select 1 from information_schema.routines where routine_schema='admin' and routine_name='fn_caller_user_id') then
    raise exception 'admin.fn_caller_user_id is missing. Nothing was changed.';
  end if;
end $$;

-- ============================================================================
-- PART 1 -- Department: add-only. Location, confirmed absent.
-- ============================================================================
-- ⚠️ department_head_employee_id IS wfo_department.manager_employee_id. The column already
--    exists, already FK's to wfo_employee within the same organization -- it is not renamed;
--    the frontend labels it "Department Head".
--
-- ⚠️ wfo_department_org_code_key ALREADY EXISTS -- confirmed via pg_indexes, not pg_constraint
--    (it is a plain CREATE UNIQUE INDEX, not an ALTER TABLE ... ADD CONSTRAINT, so it never
--    showed up in the pg_constraint listing this migration's first draft checked). It is
--    case-insensitive (unique on (organization_id, upper(department_code))), stricter than what
--    was about to be added here. Nothing to do -- reused as-is, not duplicated.

alter table wfo.wfo_department
  add column if not exists country_id bigint references admin.country(country_id),
  add column if not exists state_id bigint references admin.state(state_id),
  add column if not exists city_id bigint references admin.city(city_id),
  -- ⚠️ address_line1/2, NOT address_line_1/_2. Matches the naming already live on
  --    wfo_employee_address -- one convention inside this schema, not two.
  add column if not exists address_line1 text,
  add column if not exists address_line2 text,
  add column if not exists building_name text,
  add column if not exists building_number text,
  add column if not exists floor_number text,
  add column if not exists suite_number text,
  add column if not exists block_number text,
  add column if not exists postal_code text;

-- ============================================================================
-- PART 2 -- Job: wfo_job_org_code_key already exists (same pg_indexes finding as PART 1).
-- Nothing to add.
-- ============================================================================

-- ============================================================================
-- PART 3 -- Skill: wfo_skill_org_code_key already exists (same finding). Nothing to add.
-- ============================================================================

-- ============================================================================
-- PART 4 -- Employee: add-only. previous_employee_id (rehire chain), profile photo reference,
-- one-current-active-employment-per-org-per-user, all confirmed absent.
-- ============================================================================
alter table wfo.wfo_employee
  add column if not exists previous_employee_id uuid,
  add column if not exists profile_image_path text,
  add column if not exists profile_image_updated_at timestamptz;

do $$
begin
  -- Same-organization FK, same shape as manager_fkey/department_fkey above it.
  if not exists (select 1 from pg_constraint where conname = 'wfo_employee_previous_fkey') then
    alter table wfo.wfo_employee
      add constraint wfo_employee_previous_fkey
      foreign key (organization_id, previous_employee_id)
      references wfo.wfo_employee (organization_id, employee_id)
      on delete restrict;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'wfo_employee_not_own_previous') then
    alter table wfo.wfo_employee
      add constraint wfo_employee_not_own_previous check (previous_employee_id is distinct from employee_id);
  end if;
end $$;

-- ⚠️ "CURRENT ACTIVE" READ AS "NOT TERMINATED". wfo_employee_employment_status_check already
--    constrains employment_status to prospective/active/on_leave/on_notice/suspended/terminated
--    -- every status except terminated represents an open employment. A rehire is only possible
--    once the prior row is moved to 'terminated', which is exactly what makes this a partial
--    unique index rather than a plain one: the OLD (terminated) row and the NEW row can coexist
--    with the same (organization_id, app_user_id), because only one of them is "current".
create unique index if not exists wfo_employee_one_current_per_org_user
  on wfo.wfo_employee (organization_id, app_user_id)
  where app_user_id is not null and employment_status <> 'terminated';

-- ============================================================================
-- PART 5 -- Employee skill: verification columns. Confirmed absent -- "cannot self-verify" has
-- nothing to enforce without them.
-- ============================================================================
alter table wfo.wfo_employee_skill
  add column if not exists is_verified boolean not null default false,
  add column if not exists verified_by bigint references admin.app_user(user_id) on delete restrict,
  add column if not exists verified_at timestamptz;

-- ============================================================================
-- PART 6 -- Employee personal: NEW table. Confirmed missing (its stamp-audit trigger function
-- already existed live, orphaned -- created ahead of the table it was meant for). Read-only to
-- the employee, self and org tiers only per this build (no TEAM tier -- managers do not see
-- personal/identity data, matching the Design Lock's own table above wfo_employee_personal).
-- ============================================================================
create table if not exists wfo.wfo_employee_personal (
  employee_personal_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  employee_id uuid not null,
  date_of_birth date,
  gender text,
  marital_status text,
  nationality text,
  personal_email text,
  personal_phone text,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  constraint wfo_employee_personal_org_employee_key unique (organization_id, employee_id),
  constraint wfo_employee_personal_employee_fkey
    foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict
);

alter table wfo.wfo_employee_personal enable row level security;

drop trigger if exists trg_wfo_employee_personal_stamp_audit on wfo.wfo_employee_personal;
create trigger trg_wfo_employee_personal_stamp_audit
  before insert or update on wfo.wfo_employee_personal
  for each row execute function wfo.fn_wfo_employee_personal_stamp_audit();

-- ============================================================================
-- PART 7 -- Certification: NEW table. Confirmed missing anywhere in the schema. Smallest shape
-- that satisfies "employee can add/update own; cannot self-verify".
-- ============================================================================
create table if not exists wfo.wfo_employee_certification (
  employee_certification_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  employee_id uuid not null,
  certification_name text not null,
  issuing_authority text,
  credential_id text,
  issue_date date,
  expiry_date date,
  is_verified boolean not null default false,
  verified_by bigint references admin.app_user(user_id) on delete restrict,
  verified_at timestamptz,
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  constraint wfo_employee_certification_name_not_blank check (btrim(certification_name) <> ''),
  constraint wfo_employee_certification_dates check (expiry_date is null or issue_date is null or expiry_date >= issue_date),
  constraint wfo_employee_certification_employee_fkey
    foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict
);

alter table wfo.wfo_employee_certification enable row level security;

create or replace function wfo.fn_wfo_employee_certification_stamp_audit()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
begin
  if tg_op = 'INSERT' then
    new.created_by := admin.fn_caller_user_id();
    new.updated_by := admin.fn_caller_user_id();
  else
    new.updated_by := admin.fn_caller_user_id();
    new.created_by := old.created_by;
  end if;
  new.updated_at := now();
  return new;
end;
$function$;

drop trigger if exists trg_wfo_employee_certification_stamp_audit on wfo.wfo_employee_certification;
create trigger trg_wfo_employee_certification_stamp_audit
  before insert or update on wfo.wfo_employee_certification
  for each row execute function wfo.fn_wfo_employee_certification_stamp_audit();

-- ============================================================================
-- PART 8 -- Resume / document metadata: NEW table. No employee document/resume model exists
-- anywhere in wfo (confirmed against the full live table list). Metadata only -- files live in
-- private Storage (PART 12).
-- ============================================================================
create table if not exists wfo.wfo_employee_document (
  employee_document_id uuid primary key default gen_random_uuid(),
  organization_id bigint not null references admin.organization(organization_id) on delete restrict,
  employee_id uuid not null,
  document_type text not null,
  file_name text not null,
  storage_path text not null,
  uploaded_at timestamptz not null default now(),
  status boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  created_by bigint references admin.app_user(user_id) on delete restrict,
  updated_by bigint references admin.app_user(user_id) on delete restrict,
  constraint wfo_employee_document_type_check check (document_type in ('short_resume', 'detailed_resume')),
  -- One current file per employee per document type -- a re-upload replaces the storage object
  -- (see the service, which removes the previous file first) and this keeps the metadata table
  -- in the same one-row shape.
  constraint wfo_employee_document_employee_type_key unique (employee_id, document_type),
  constraint wfo_employee_document_employee_fkey
    foreign key (organization_id, employee_id) references wfo.wfo_employee(organization_id, employee_id) on delete restrict
);

alter table wfo.wfo_employee_document enable row level security;

create or replace function wfo.fn_wfo_employee_document_stamp_audit()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'pg_temp'
as $function$
begin
  if tg_op = 'INSERT' then
    new.created_by := admin.fn_caller_user_id();
    new.updated_by := admin.fn_caller_user_id();
  else
    new.updated_by := admin.fn_caller_user_id();
    new.created_by := old.created_by;
  end if;
  new.updated_at := now();
  return new;
end;
$function$;

drop trigger if exists trg_wfo_employee_document_stamp_audit on wfo.wfo_employee_document;
create trigger trg_wfo_employee_document_stamp_audit
  before insert or update on wfo.wfo_employee_document
  for each row execute function wfo.fn_wfo_employee_document_stamp_audit();

-- ============================================================================
-- PART 9 -- RLS. Org-tier policies follow the exact live pattern already on wfo_department /
-- wfo_job / wfo_skill (admin.fn_has_interface_privilege_in_org(organization_id, ARRAY[...], priv))
-- -- not a new shape. Self-tier policies follow the exact live pattern already on
-- wfo_employee_contact_self_select / wfo_employee_address_self_select (grant check + EXISTS
-- against wfo_employee.app_user_id = admin.fn_caller_user_id()) -- also not a new shape.
-- ============================================================================

-- -- employee_personal: self (READ only) + org tier. No TEAM tier in this build.
drop policy if exists wfo_employee_personal_select on wfo.wfo_employee_personal;
create policy wfo_employee_personal_select on wfo.wfo_employee_personal
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_PERSONAL']::text[], 'READ')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_personal.organization_id
        and e.employee_id = wfo_employee_personal.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
    or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ')
  );
drop policy if exists wfo_employee_personal_insert on wfo.wfo_employee_personal;
create policy wfo_employee_personal_insert on wfo.wfo_employee_personal
  for insert
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE'));
drop policy if exists wfo_employee_personal_update on wfo.wfo_employee_personal;
create policy wfo_employee_personal_update on wfo.wfo_employee_personal
  for update
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'))
  with check (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE'));
drop policy if exists wfo_employee_personal_delete on wfo.wfo_employee_personal;
create policy wfo_employee_personal_delete on wfo.wfo_employee_personal
  for delete
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

-- -- employee_skill: add SELF tier (WFO_MY_SKILL). Org tier (WFO_RESOURCES) already exists,
-- untouched. Self INSERT/UPDATE cannot set is_verified = true -- that is the entire enforcement
-- of "cannot self-verify": the WITH CHECK simply never admits true from this policy's path.
drop policy if exists wfo_employee_skill_self_select on wfo.wfo_employee_skill;
create policy wfo_employee_skill_self_select on wfo.wfo_employee_skill
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'READ')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_skill.organization_id
        and e.employee_id = wfo_employee_skill.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  );
drop policy if exists wfo_employee_skill_self_insert on wfo.wfo_employee_skill;
create policy wfo_employee_skill_self_insert on wfo.wfo_employee_skill
  for insert
  with check (
    is_verified = false
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'CREATE')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_skill.organization_id
        and e.employee_id = wfo_employee_skill.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  );
drop policy if exists wfo_employee_skill_self_update on wfo.wfo_employee_skill;
create policy wfo_employee_skill_self_update on wfo.wfo_employee_skill
  for update
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'UPDATE')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_skill.organization_id
        and e.employee_id = wfo_employee_skill.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  )
  with check (
    is_verified = false
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_SKILL']::text[], 'UPDATE')
  );

-- -- employee_certification: self (RCU, cannot self-verify) + org tier (RCUD via WFO_RESOURCES,
-- consistent with the org-tier code already governing every other employee-owned WFO table).
drop policy if exists wfo_employee_certification_select on wfo.wfo_employee_certification;
create policy wfo_employee_certification_select on wfo.wfo_employee_certification
  for select
  using (
    (
      admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CERTIFICATION']::text[], 'READ')
      and exists (
        select 1 from wfo.wfo_employee e
        where e.organization_id = wfo_employee_certification.organization_id
          and e.employee_id = wfo_employee_certification.employee_id
          and e.app_user_id is not null
          and e.app_user_id = admin.fn_caller_user_id()
      )
    )
    or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ')
  );
drop policy if exists wfo_employee_certification_self_insert on wfo.wfo_employee_certification;
create policy wfo_employee_certification_self_insert on wfo.wfo_employee_certification
  for insert
  with check (
    is_verified = false
    and (
      (
        admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CERTIFICATION']::text[], 'CREATE')
        and exists (
          select 1 from wfo.wfo_employee e
          where e.organization_id = wfo_employee_certification.organization_id
            and e.employee_id = wfo_employee_certification.employee_id
            and e.app_user_id is not null
            and e.app_user_id = admin.fn_caller_user_id()
        )
      )
      or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'CREATE')
    )
  );
drop policy if exists wfo_employee_certification_self_update on wfo.wfo_employee_certification;
create policy wfo_employee_certification_self_update on wfo.wfo_employee_certification
  for update
  using (
    (
      admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CERTIFICATION']::text[], 'UPDATE')
      and exists (
        select 1 from wfo.wfo_employee e
        where e.organization_id = wfo_employee_certification.organization_id
          and e.employee_id = wfo_employee_certification.employee_id
          and e.app_user_id is not null
          and e.app_user_id = admin.fn_caller_user_id()
      )
    )
    or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')
  )
  with check (
    -- The employee's own arm can never set is_verified true; the org-tier arm (HR/WFO admin
    -- through WFO_RESOURCES) is not required to keep it false.
    is_verified = false
    or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'UPDATE')
  );
drop policy if exists wfo_employee_certification_delete on wfo.wfo_employee_certification;
create policy wfo_employee_certification_delete on wfo.wfo_employee_certification
  for delete
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

-- -- employee_document (resume metadata): self (RCU on own rows) + org tier (R via WFO_RESOURCES).
drop policy if exists wfo_employee_document_select on wfo.wfo_employee_document;
create policy wfo_employee_document_select on wfo.wfo_employee_document
  for select
  using (
    (
      admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'READ')
      and exists (
        select 1 from wfo.wfo_employee e
        where e.organization_id = wfo_employee_document.organization_id
          and e.employee_id = wfo_employee_document.employee_id
          and e.app_user_id is not null
          and e.app_user_id = admin.fn_caller_user_id()
      )
    )
    or admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'READ')
  );
drop policy if exists wfo_employee_document_self_insert on wfo.wfo_employee_document;
create policy wfo_employee_document_self_insert on wfo.wfo_employee_document
  for insert
  with check (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'CREATE')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_document.organization_id
        and e.employee_id = wfo_employee_document.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  );
drop policy if exists wfo_employee_document_self_update on wfo.wfo_employee_document;
create policy wfo_employee_document_self_update on wfo.wfo_employee_document
  for update
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'UPDATE')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_document.organization_id
        and e.employee_id = wfo_employee_document.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  )
  with check (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_RESUME']::text[], 'UPDATE')
  );
drop policy if exists wfo_employee_document_delete on wfo.wfo_employee_document;
create policy wfo_employee_document_delete on wfo.wfo_employee_document
  for delete
  using (admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_RESOURCES']::text[], 'DELETE'));

-- -- Contacts & Addresses: read-only self service per this build. Retarget the two existing
-- self-select policies from the interface being renamed (WFO_PROFILE -> WFO_MY_PROFILE, PART 10)
-- to the interface this prompt actually assigns Contacts & Addresses to: WFO_MY_CONTACT.
-- ⚠️ NO self INSERT/UPDATE/DELETE POLICY IS ADDED. "Contacts & Addresses: READ ONLY for this
--    build" -- the org-tier policies (WFO_EMPLOYEE_CONTACT, unchanged) remain the only write path.
drop policy if exists wfo_employee_contact_self_select on wfo.wfo_employee_contact;
create policy wfo_employee_contact_self_select on wfo.wfo_employee_contact
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CONTACT']::text[], 'READ')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_contact.organization_id
        and e.employee_id = wfo_employee_contact.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  );
drop policy if exists wfo_employee_address_self_select on wfo.wfo_employee_address;
create policy wfo_employee_address_self_select on wfo.wfo_employee_address
  for select
  using (
    admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_CONTACT']::text[], 'READ')
    and exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = wfo_employee_address.organization_id
        and e.employee_id = wfo_employee_address.employee_id
        and e.app_user_id is not null
        and e.app_user_id = admin.fn_caller_user_id()
    )
  );

-- -- wfo_employee's own SELF-tier read: retarget from WFO_PROFILE to WFO_MY_PROFILE.
drop policy if exists wfo_employee_profile_select on wfo.wfo_employee;
create policy wfo_employee_profile_select on wfo.wfo_employee
  for select
  using (
    app_user_id is not null
    and app_user_id = admin.fn_caller_user_id()
    and admin.fn_has_interface_privilege_in_org(organization_id, array['WFO_MY_PROFILE']::text[], 'READ')
  );

-- ============================================================================
-- PART 10 -- Metadata. Reuse existing rows in place (keep interface_id, update code/name/
-- module/route/type) wherever a live row already exists for the concept this prompt names, per
-- "do not duplicate existing module/interface rows -- reuse existing rows". Insert only what has
-- no live counterpart.
-- ============================================================================
do $$
declare
  v_app_id constant bigint := 5; -- admin.application.application_code = 'WFO', confirmed live
  v_admin_module_id constant bigint := 18; -- HRADMIN, confirmed live
  v_self_module_id bigint;
  v_my_profile_id bigint;
  v_grp_org_id bigint;
  v_grp_talent_id bigint;
begin
  -- -- HR Settings: reuse module 18 in place.
  update admin.application_module
  set module_name = 'HR Settings', display_order = 80, updated_at = now()
  where module_id = v_admin_module_id;

  -- -- My Workspace: NEW module. Confirmed no WFO_SELF module exists.
  insert into admin.application_module (application_id, module_code, module_name, status, display_order)
  select v_app_id, 'WFO_SELF', 'My Workspace', true, 20
  where not exists (select 1 from admin.application_module where module_code = 'WFO_SELF' and application_id = v_app_id)
  returning module_id into v_self_module_id;
  if v_self_module_id is null then
    select module_id into v_self_module_id from admin.application_module where module_code = 'WFO_SELF' and application_id = v_app_id;
  end if;

  -- -- My Profile: reuse interface_id 66 (WFO_PROFILE) in place -- same row, new code/name/
  -- module/route, exactly the Design Lock's own ♻ convention, which keeps every existing
  -- role_interface_privilege / user_role row pointed at this interface valid with no re-grant.
  update admin.application_interface
  set interface_code = 'WFO_MY_PROFILE', interface_name = 'My Profile', module_id = v_self_module_id,
      route = '/wfo/me', interface_type = 'PAGE', is_navigable = true, display_order = 10, updated_at = now()
  where interface_code = 'WFO_PROFILE' and application_id = v_app_id;
  select interface_id into v_my_profile_id from admin.application_interface where interface_code = 'WFO_MY_PROFILE' and application_id = v_app_id;

  -- -- My Profile's tabs. TAB, non-navigable, parented to WFO_MY_PROFILE.
  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, is_navigable, route, display_order, status)
  select v_app_id, v_self_module_id, v_my_profile_id, v.code, v.name, 'TAB', false, null, v.ord, true
  from (values
    ('WFO_MY_PERSONAL', 'Personal & Identity', 10),
    ('WFO_MY_CONTACT', 'Contacts & Addresses', 20),
    ('WFO_MY_SKILL', 'Skills', 30),
    ('WFO_MY_CERTIFICATION', 'Certifications', 40),
    ('WFO_MY_RESUME', 'Resume', 50)
  ) as v(code, name, ord)
  where not exists (select 1 from admin.application_interface ai where ai.interface_code = v.code and ai.application_id = v_app_id);

  -- -- Organization Structure group.
  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, is_navigable, route, display_order, status)
  select v_app_id, v_admin_module_id, null, 'WFO_CFG_GRP_ORG', 'Organization Structure', 'GROUP', false, null, 10, true
  where not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_GRP_ORG' and application_id = v_app_id);
  select interface_id into v_grp_org_id from admin.application_interface where interface_code = 'WFO_CFG_GRP_ORG' and application_id = v_app_id;

  -- -- Departments: reuse interface_id 90 (WFO_DEPARTMENTS) in place.
  update admin.application_interface
  set interface_code = 'WFO_CFG_DEPARTMENT', interface_name = 'Departments', module_id = v_admin_module_id,
      parent_interface_id = v_grp_org_id, route = '/wfo/settings/departments', interface_type = 'PAGE',
      is_navigable = true, display_order = 10, updated_at = now()
  where interface_code = 'WFO_DEPARTMENTS' and application_id = v_app_id;

  -- -- Jobs: reuse interface_id 91 (WFO_JOBS) in place.
  update admin.application_interface
  set interface_code = 'WFO_CFG_JOB', interface_name = 'Jobs', module_id = v_admin_module_id,
      parent_interface_id = v_grp_org_id, route = '/wfo/settings/jobs', interface_type = 'PAGE',
      is_navigable = true, display_order = 20, updated_at = now()
  where interface_code = 'WFO_JOBS' and application_id = v_app_id;

  -- -- Talent Catalog group.
  insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_type, is_navigable, route, display_order, status)
  select v_app_id, v_admin_module_id, null, 'WFO_CFG_GRP_TALENT', 'Talent Catalog', 'GROUP', false, null, 20, true
  where not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_GRP_TALENT' and application_id = v_app_id);
  select interface_id into v_grp_talent_id from admin.application_interface where interface_code = 'WFO_CFG_GRP_TALENT' and application_id = v_app_id;

  -- -- Skills: reuse interface_id 93 (WFO_SKILLS) in place.
  update admin.application_interface
  set interface_code = 'WFO_CFG_SKILL', interface_name = 'Skills', module_id = v_admin_module_id,
      parent_interface_id = v_grp_talent_id, route = '/wfo/settings/skills', interface_type = 'PAGE',
      is_navigable = true, display_order = 10, updated_at = now()
  where interface_code = 'WFO_SKILLS' and application_id = v_app_id;

  -- ⚠️ WFO_EMPLOYEE_CONTACT (interface_id 92) IS DELIBERATELY UNTOUCHED. It is not part of the
  --    structure this prompt asks for (no Contacts settings page in this build) and nothing here
  --    references it; it keeps governing wfo_employee_contact/address's org-tier RLS unchanged.

  -- -- component_key: which frontend component renders each PAGE. See
  --    src/features/wfo/wfo-component-registry.ts for the matching allowlist entries.
  update admin.application_interface set component_key = 'wfo.my-profile' where interface_code = 'WFO_MY_PROFILE' and application_id = v_app_id;
  update admin.application_interface set component_key = 'wfo.settings.departments' where interface_code = 'WFO_CFG_DEPARTMENT' and application_id = v_app_id;
  update admin.application_interface set component_key = 'wfo.settings.jobs' where interface_code = 'WFO_CFG_JOB' and application_id = v_app_id;
  update admin.application_interface set component_key = 'wfo.settings.skills' where interface_code = 'WFO_CFG_SKILL' and application_id = v_app_id;
end $$;

-- ============================================================================
-- PART 11 -- Grants. Whoever already held the renamed interfaces keeps holding them (same
-- interface_id, per PART 10's reuse-in-place). New TAB interfaces need their own grants, or a
-- role that already has WFO_PROFILE READ (now WFO_MY_PROFILE) would land on a My Profile page
-- with no tab content visible. Granted to every role that already holds READ on the renamed
-- WFO_MY_PROFILE interface -- i.e. whoever could already reach /wfo/profile keeps the same reach
-- at /wfo/me, tabs included. This is additive only: no role gains an interface it did not
-- already have a grant path to.
-- ============================================================================
do $$
declare
  v_app_id constant bigint := 5;
  v_read_id bigint;
  v_create_id bigint;
  v_update_id bigint;
begin
  select privilege_id into v_read_id from admin.privilege where privilege_code = 'READ';
  select privilege_id into v_create_id from admin.privilege where privilege_code = 'CREATE';
  select privilege_id into v_update_id from admin.privilege where privilege_code = 'UPDATE';

  -- My Profile tabs: READ for every role holding WFO_MY_PROFILE READ; CREATE/UPDATE additionally
  -- for Skills/Certifications/Resume (self-maintained), matching this prompt's access section
  -- exactly (Personal and Contacts stay READ-only).
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select rip.role_id, tab.interface_id, v_read_id, 'ALLOW', true
  from admin.role_interface_privilege rip
  join admin.application_interface owner_iface on owner_iface.interface_id = rip.interface_id and owner_iface.interface_code = 'WFO_MY_PROFILE'
  join admin.privilege p on p.privilege_id = rip.privilege_id and p.privilege_code = 'READ'
  join admin.application_interface tab on tab.application_id = v_app_id
    and tab.interface_code in ('WFO_MY_PERSONAL', 'WFO_MY_CONTACT', 'WFO_MY_SKILL', 'WFO_MY_CERTIFICATION', 'WFO_MY_RESUME')
  where rip.status and rip.effect = 'ALLOW'
    and not exists (
      select 1 from admin.role_interface_privilege existing
      where existing.role_id = rip.role_id and existing.interface_id = tab.interface_id and existing.privilege_id = v_read_id
    );

  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
  select rip.role_id, tab.interface_id, priv.privilege_id, 'ALLOW', true
  from admin.role_interface_privilege rip
  join admin.application_interface owner_iface on owner_iface.interface_id = rip.interface_id and owner_iface.interface_code = 'WFO_MY_PROFILE'
  join admin.privilege p on p.privilege_id = rip.privilege_id and p.privilege_code = 'READ'
  join admin.application_interface tab on tab.application_id = v_app_id
    and tab.interface_code in ('WFO_MY_SKILL', 'WFO_MY_CERTIFICATION', 'WFO_MY_RESUME')
  cross join (select v_create_id as privilege_id union select v_update_id) as priv
  where rip.status and rip.effect = 'ALLOW'
    and not exists (
      select 1 from admin.role_interface_privilege existing
      where existing.role_id = rip.role_id and existing.interface_id = tab.interface_id and existing.privilege_id = priv.privilege_id
    );
end $$;

-- ============================================================================
-- PART 12 -- Private storage: profile photo and resume. Neither bucket exists live (confirmed:
-- only the three public branding buckets -- application-logos, application-watermarks,
-- country-flags -- have a row in storage.buckets; user-profile-images, already referenced by
-- src/features/app-users/components/ProfilePicture.tsx, has neither a bucket row nor a storage
-- policy, so admin's own profile-photo upload is silently non-functional today. Pre-existing gap,
-- not touched here -- WFO gets its own buckets rather than colluding with that one.
-- ============================================================================
insert into storage.buckets (id, name, public)
select 'employee-profile-images', 'employee-profile-images', false
where not exists (select 1 from storage.buckets where id = 'employee-profile-images');

insert into storage.buckets (id, name, public)
select 'employee-documents', 'employee-documents', false
where not exists (select 1 from storage.buckets where id = 'employee-documents');

-- Folder convention: {employee_id}/... . storage.foldername(name) splits the object path on '/'
-- and returns it as an array; [1] is the first segment, i.e. the folder.
drop policy if exists "employee manages own profile photo" on storage.objects;
create policy "employee manages own profile photo" on storage.objects
  for all
  using (
    bucket_id = 'employee-profile-images'
    and (storage.foldername(name))[1] = (
      select e.employee_id::text from wfo.wfo_employee e
      where e.app_user_id = admin.fn_caller_user_id()
      limit 1
    )
  )
  with check (
    bucket_id = 'employee-profile-images'
    and (storage.foldername(name))[1] = (
      select e.employee_id::text from wfo.wfo_employee e
      where e.app_user_id = admin.fn_caller_user_id()
      limit 1
    )
  );

drop policy if exists "employee manages own documents" on storage.objects;
create policy "employee manages own documents" on storage.objects
  for all
  using (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = (
      select e.employee_id::text from wfo.wfo_employee e
      where e.app_user_id = admin.fn_caller_user_id()
      limit 1
    )
  )
  with check (
    bucket_id = 'employee-documents'
    and (storage.foldername(name))[1] = (
      select e.employee_id::text from wfo.wfo_employee e
      where e.app_user_id = admin.fn_caller_user_id()
      limit 1
    )
  );

-- ============================================================================
-- PART 13 -- Functions.
-- ============================================================================

-- Narrowly scoped: updates ONLY the caller's own profile_image_path/profile_image_updated_at.
-- No generic UPDATE is granted on wfo_employee for self -- see PART 9's absence of a self-tier
-- UPDATE policy on wfo_employee.
create or replace function wfo.fn_update_my_profile_photo(p_path text, p_updated_at timestamptz default now())
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_user_id bigint;
  v_updated integer;
begin
  v_user_id := admin.fn_caller_user_id();
  if v_user_id is null then
    raise exception 'No active app user found for the current session.';
  end if;

  update wfo.wfo_employee
  set profile_image_path = p_path,
      profile_image_updated_at = p_updated_at,
      updated_by = v_user_id,
      updated_at = now()
  where app_user_id = v_user_id;

  get diagnostics v_updated = row_count;
  if v_updated = 0 then
    raise exception 'No employee record is linked to the current session.';
  end if;
end;
$function$;

revoke all on function wfo.fn_update_my_profile_photo(text, timestamptz) from public;
grant execute on function wfo.fn_update_my_profile_photo(text, timestamptz) to authenticated;

-- HR's "search eligible App Users" step. SECURITY DEFINER because it reads admin.app_user across
-- the org boundary that PostgREST/RLS alone would require a join the client cannot express
-- (app_user has no wfo_employee column to filter by). Eligible = active in the caller's active
-- organization, not already linked to a current (non-terminated) employee row in it.
create or replace function wfo.fn_eligible_app_users_for_employee(p_search text default null)
returns table (user_id bigint, email text, display_name text)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org_id bigint;
begin
  if not admin.fn_has_interface_privilege_in_org(admin.fn_caller_organization_id(), array['WFO_RESOURCES']::text[], 'CREATE') then
    raise exception 'You are not authorized to create employees in this organization.';
  end if;

  v_org_id := admin.fn_caller_organization_id();
  if v_org_id is null then
    raise exception 'No active organization for the current session.';
  end if;

  return query
  select au.user_id, au.email::text, au.display_name::text
  from admin.app_user au
  where au.organization_id = v_org_id
    and au.status = true
    and (p_search is null or btrim(p_search) = '' or au.display_name ilike '%' || p_search || '%' or au.email ilike '%' || p_search || '%')
    and not exists (
      select 1 from wfo.wfo_employee e
      where e.organization_id = v_org_id
        and e.app_user_id = au.user_id
        and e.employment_status <> 'terminated'
    )
  order by au.display_name
  limit 25;
end;
$function$;

revoke all on function wfo.fn_eligible_app_users_for_employee(text) from public;
grant execute on function wfo.fn_eligible_app_users_for_employee(text) to authenticated;

-- ============================================================================
-- PART 14 -- Closing assertions.
-- ============================================================================
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema='wfo' and table_name='wfo_employee' and column_name='previous_employee_id') then
    raise exception 'POST-CONDITION FAILED: previous_employee_id was not added.';
  end if;
  if to_regclass('wfo.wfo_employee_personal') is null then raise exception 'POST-CONDITION FAILED: wfo_employee_personal was not created.'; end if;
  if to_regclass('wfo.wfo_employee_certification') is null then raise exception 'POST-CONDITION FAILED: wfo_employee_certification was not created.'; end if;
  if to_regclass('wfo.wfo_employee_document') is null then raise exception 'POST-CONDITION FAILED: wfo_employee_document was not created.'; end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_MY_PROFILE') then
    raise exception 'POST-CONDITION FAILED: WFO_MY_PROFILE was not created.';
  end if;
  if not exists (select 1 from admin.application_interface where interface_code = 'WFO_CFG_DEPARTMENT') then
    raise exception 'POST-CONDITION FAILED: WFO_CFG_DEPARTMENT was not created.';
  end if;
  if to_regprocedure('wfo.fn_update_my_profile_photo(text, timestamptz)') is null then
    raise exception 'POST-CONDITION FAILED: fn_update_my_profile_photo was not created.';
  end if;
  if not exists (select 1 from storage.buckets where id = 'employee-profile-images') then
    raise exception 'POST-CONDITION FAILED: employee-profile-images bucket was not created.';
  end if;
  raise notice 'WFO P1 foundation migration complete: department/job/skill code uniqueness, department location, employee rehire chain and photo columns, employee_skill verification, employee_personal/certification/document tables, WFO_SELF module and My Profile/HR Settings metadata, self-tier RLS, profile-photo and eligible-user functions, two private storage buckets.';
end $$;

commit;

notify pgrst, 'reload schema';

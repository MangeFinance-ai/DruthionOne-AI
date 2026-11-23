-- Workforce EMPLOYEE + MY PROFILE foundation: explicit global-role assignability, role authority, employee creation with personal / contact /
-- address, idempotent create, employee access management, and an Auth-UUID, active-organization My Profile (read + allowed self-service writes).
--
-- DEPENDS ON 20260930230000, 240000, 250000, 260000, 270000 and 280000 (it calls admin.fn_session_must_change_password). NOT APPLIED to any
-- database. Do not apply until Backend Phase 1 has been rehearsed on a scratch copy; this file is part of that rehearsal, after 290000.
-- ROLLBACK: supabase/rollbacks/20260930300000_wfo_employee_profile_foundation_rollback.sql
--
-- ============================================================================================
-- WHY THIS EXISTS (findings, each verified in the repository's migrations; NONE has been observed on a running database)
-- ============================================================================================
--   F1. GLOBAL ROLES HAD NO EXPLICIT "ORGANIZATION ADMINISTRATORS MAY ASSIGN THIS" MARKER. The employee flow offered every global role that the
--       organization had enabled (organization_role) except ADMIN -- which includes the application-administrator templates the platform
--       grants automatically. "Global" was standing in for "assignable".
--   F2. NOTHING ENFORCED THAT A ROLE STAYS WITHIN THE GRANTER'S AUTHORITY. admin.fn_assign_access checks that the caller may manage access
--       (USER_ROLES / ACCESS_ASSIGNMENTS), not that the role's privileges are ones the caller holds. 270000's credential gate catches a NEW
--       login at commit; nothing covered changing an EXISTING employee's roles.
--   F3. EMPLOYEE CREATION WROTE ONLY THE EMPLOYEE ROW. wfo.fn_hire_employee (the older path) wrote personal / contact / address; the current
--       provisioning workflow did not, so those never reached the database from New Employee.
--   F4. A REPLAYED "CREATE EMPLOYEE" (no login) CREATED ANOTHER EMPLOYEE: there was no request identity.
--   F5. MY PROFILE READ THROUGH FRAGILE, NUMERIC, UN-SCOPED PATHS. 20260930130000 replaced the self-tier arms of wfo_employee_personal_select,
--       wfo_employee_certification_select / _self_insert / _self_update and wfo_employee_document_select with ORG-TIER-ONLY definitions of the
--       same names -- so an ordinary employee can read neither their personal data nor their certifications and cannot add one -- and every
--       remaining self policy keys on the numeric app_user_id and checks privilege in the ROW'S organization, not the active one.
--       wfo.fn_my_profile_summary returned a row for EVERY organization the person is an employee in and keyed on the numeric id.
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   PART A  admin.role.org_assignable (default FALSE): a GLOBAL role is offered to Organization Administrators only when a platform administrator
--           has EXPLICITLY marked it (admin.fn_set_role_org_assignable). No backfill: nothing global becomes assignable by accident. A COMPANY
--           role (owned by the organization) needs no flag. admin.fn_role_within_caller_authority(role, org): every ALLOW privilege the role
--           would materialize in the organization is one the CALLER holds (FULL_ACCESS expanded to CRUD, as the RBAC engine does).
--   PART B  wfo.fn_assignable_roles(): for the ACTIVE organization, the roles the caller may offer, per provisioned application, in exactly two
--           scopes -- 'global' (explicitly marked) and 'company' (owned by this organization) -- already filtered to the caller's authority.
--   PART C  wfo.wfo_employee.creation_request_id (+ unique index), wfo.fn_employee_by_request (idempotent creation) and wfo.fn_employee_foundation_ready
--           (the browser's version marker: absent = upgrade pending).
--   PART D  wfo.fn_write_employee_profile (postgres-only) and wfo.fn_provision_employee (rebuilt from the 270000 body; every change is marked
--           300000): global roles must be marked, roles must be within the caller's authority, personal / contacts / addresses are written in
--           the same transaction, a replayed request creates nothing new.
--   PART E  wfo.fn_employee_access / fn_grant_employee_role / fn_revoke_employee_role: read and change an EXISTING employee's roles by Auth UUID
--           (the employee is identified by employee_id ONLY to find the record; every grant is keyed by the login's Auth UUID). A grant needs the
--           same role rules as creation; a revoke additionally needs STRICT DOMINANCE over the target (the 240000 credential rule).
--   PART F  wfo.fn_my_profile (read model), fn_update_my_profile (ALLOW-LIST of self-editable fields), fn_save_my_skill, fn_save_my_certification,
--           and wfo.fn_my_profile_summary rebuilt from the 110100 body. All are keyed by auth.uid() and the ACTIVE organization, refuse a session
--           that must still change its temporary password, return NO compensation, and reject every protected field by name.
--
-- ⚠️ PROTECTED FROM THE EMPLOYEE (fn_update_my_profile refuses them with 42501, whatever the interface grants): manager, department, job, hire
--    date, employment status and type, salary / compensation, roles, application grants, employee number, work email, title, legal name,
--    organization, login identity. They change only through a separate authorized process.
-- ⚠️ CONTACT / ADDRESS VOCABULARY IS DELIBERATELY NARROW AND MATCHES THE LIVE CHECK CONSTRAINTS (read from DruthionOne, read-only, 2026-09-26):
--    contact_type 'PHONE' with contact_usage MOBILE (default) / HOME / OTHER -- the constraint allows a PERSONAL usage only for EMAIL, and the
--    value must match ^\+?[0-9 ().-]{5,32}$ with 5-20 digits; address_type 'HOME' -- the constraint is UPPERCASE, and country_id is NOT NULL, so an
--    address takes its country from the payload (validated against admin.country) or, when none is given, from the ORGANIZATION.
--    An earlier draft of this file (and the OLDER wfo.fn_hire_employee, which is NOT changed here) wrote lowercase 'phone' / 'personal' / 'home'
--    with no country: every such insert violates a live constraint. Widening the vocabulary is a reviewed change.
-- ⚠️ ASSUMPTIONS ABOUT TABLES THIS REPOSITORY DOES NOT CREATE (wfo_employee_contact / _address / _project, wfo_project, wfo_skill,
--    admin.organization_location) are ASSERTED in PART 0 by column name; a mismatch stops the migration with the missing column named.
-- ⚠️ TRANSITIONAL IDENTITY BLOCKER: this migration keeps admin.fn_create_login_profile, admin.fn_assign_access and
--    admin.fn_can_reset_user_credentials because admin.user_organization/user_role/context still require bigint keys and
--    AuthContext still resolves admin.app_user before loading membership and grants. The employee row itself is linked only through
--    auth_user_id and this function never writes wfo_employee.app_user_id. Removing admin.app_user from the provisioning and sign-in
--    path requires a separate compatibility migration that changes those shared platform contracts together; it is not hidden here.
-- ⚠️ NOT COVERED: the photo (still the numeric fn_update_my_profile_photo; a proposal exists), document UPLOAD (still direct table + Storage
--    writes under their existing policies), and any manager / team view.

begin;

set local check_function_bodies = off;

-- ============================================================================================
-- PART 0: PREFLIGHT
-- ============================================================================================
do $$
declare
  v_md5 text;
  v_missing text := '';
  v_spec text[][] := array[
    ['wfo_employee', 'employee_id,organization_id,auth_user_id,app_user_id,employee_number,first_name,middle_name,last_name,preferred_name,work_email,work_phone,title,department_id,job_id,manager_employee_id,employment_type,employment_status,hire_date,work_location_id,work_location,profile_image_path,profile_image_updated_at,created_at'],
    ['wfo_employee_personal', 'employee_personal_id,organization_id,employee_id,date_of_birth,gender,marital_status,nationality,personal_email,personal_phone'],
    ['wfo_employee_contact', 'employee_contact_id,organization_id,employee_id,contact_type,contact_usage,contact_value,is_primary,status'],
    ['wfo_employee_address', 'employee_address_id,organization_id,employee_id,address_type,address_line1,address_line2,city_name,postal_code,country_id,is_primary,status'],
    ['wfo_employee_skill', 'employee_skill_id,organization_id,employee_id,skill_id,proficiency_level,is_verified'],
    ['wfo_skill', 'skill_id,organization_id,skill_name'],
    ['wfo_employee_certification', 'employee_certification_id,organization_id,employee_id,certification_name,issuing_authority,credential_id,issue_date,expiry_date,is_verified,status'],
    ['wfo_employee_document', 'employee_document_id,organization_id,employee_id,document_type,file_name,storage_path,uploaded_at,status'],
    ['wfo_department', 'department_id,organization_id,department_name'],
    ['wfo_job', 'job_id,organization_id,job_title'],
    ['wfo_project', 'project_id,organization_id,project_code,project_name,client_name,status,start_date,end_date'],
    ['wfo_employee_project', 'organization_id,employee_id,project_id']
  ];
  i integer;
  v_cols text;
  c text;
begin
  if to_regprocedure('wfo.fn_assert_login_provenance(uuid,text)') is null or to_regprocedure('wfo.fn_provision_employee(jsonb)') is null then
    raise exception '20260930300000 requires 20260930270000_employee_login_atomicity_and_provenance.sql to be applied first.';
  end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then
    raise exception '20260930300000 requires 20260930280000_server_enforced_password_change_guard.sql to be applied first.';
  end if;
  if to_regprocedure('admin.fn_effective_organization_application(bigint,bigint)') is null
     or to_regprocedure('admin.fn_effective_interface_privileges(uuid,bigint)') is null
     or to_regprocedure('admin.fn_assign_access(bigint[],bigint[],bigint)') is null
     or to_regprocedure('admin.fn_remove_access(bigint,bigint,bigint)') is null
     or to_regprocedure('admin.fn_can_reset_user_credentials(bigint)') is null
     or to_regprocedure('admin.fn_legacy_user_id_for(uuid)') is null
     or to_regprocedure('admin.fn_is_confirmed_administrator()') is null
     or to_regprocedure('wfo.fn_can_provision_employee(boolean)') is null then
    raise exception 'A function this migration builds on is missing (230000 / 240000 / 250000 / 270000).';
  end if;
  if to_regclass('admin.role') is null or to_regclass('admin.organization_role') is null or to_regclass('admin.role_application') is null
     or to_regclass('admin.role_interface_privilege') is null or to_regclass('admin.user_role') is null or to_regclass('admin.organization_location') is null
     or to_regclass('admin.country') is null or to_regclass('admin.organization') is null then
    raise exception 'An admin table this migration builds on is missing.';
  end if;
  -- An address needs a country (wfo_employee_address.country_id is NOT NULL, FK admin.country): the organization's is the default, the country's status gates it.
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'organization' and column_name = 'country_id')
     or not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'country' and column_name in ('country_id', 'status') having count(*) = 2) then
    raise exception 'admin.organization.country_id and admin.country(country_id, status) are required (an address needs a country).';
  end if;
  for i in 1 .. array_length(v_spec, 1) loop
    if to_regclass('wfo.' || v_spec[i][1]) is null then
      v_missing := v_missing || ' wfo.' || v_spec[i][1] || ' (table);';
      continue;
    end if;
    for c in select unnest(string_to_array(v_spec[i][2], ',')) loop
      if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = v_spec[i][1] and column_name = c) then
        v_missing := v_missing || ' wfo.' || v_spec[i][1] || '.' || c || ';';
      end if;
    end loop;
  end loop;
  if v_missing <> '' then
    raise exception 'The connected database does not have what this migration assumes (nothing was changed):%', v_missing;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_md5 <> 'a27458e4708b0ac19ddc54a6175ae219' and v_md5 <> '8be18e976f3e469c5beb8dd55a5626f3' then
    raise exception 'wfo.fn_provision_employee has changed since 20260930270000 (current md5 %). Replacing it would overwrite that change.', v_md5;
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_md5 from pg_proc p where p.oid = to_regprocedure('wfo.fn_my_profile_summary()');
  if v_md5 is null or (v_md5 <> '65daa1661859ae9e8bfcfe2c91c36452' and v_md5 <> '126e37d7c3f5fa49a3f02bea36b4f4b6') then
    raise exception 'wfo.fn_my_profile_summary is missing or has changed since 20260930110100 (current md5 %).', v_md5;
  end if;
end $$;

-- ============================================================================================
-- PART A: ROLE ASSIGNABILITY AND AUTHORITY
-- ============================================================================================
alter table admin.role add column if not exists org_assignable boolean not null default false;
comment on column admin.role.org_assignable is
  'For a GLOBAL role (organization_id IS NULL): true = a platform administrator has EXPLICITLY allowed Organization Administrators to assign it. Default false; never backfilled. Meaningless for an organization-owned role, which is always assignable within its organization.';

create or replace function admin.fn_set_role_org_assignable(p_role_id bigint, p_assignable boolean)
returns void
language plpgsql
security definer
set search_path to 'admin', 'pg_temp'
as $function$
begin
  if auth.uid() is null then
    raise exception 'Authentication is required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if not admin.fn_is_confirmed_administrator() then
    raise exception 'Only a confirmed System Administrator may change whether Organization Administrators can assign a role.' using errcode = '42501';
  end if;
  if p_assignable is null then
    raise exception 'true or false is required.' using errcode = '23514';
  end if;
  update admin.role set org_assignable = p_assignable
  where role_id = p_role_id and organization_id is null and status = true and role_code <> 'ADMIN';
  if not found then
    raise exception 'Role % is not an active global role that can be marked assignable.', p_role_id using errcode = 'P0002';
  end if;
end;
$function$;

-- Every privilege the role would materialize in the organization is one the CALLER holds. FULL_ACCESS expands to CRUD on both sides, exactly as
-- admin.fn_effective_interface_privileges expands it. Only interfaces of applications PROVISIONED to the organization count (the rest never materialize).
create or replace function admin.fn_role_within_caller_authority(p_role_id bigint, p_organization_id bigint)
returns boolean
language sql
stable
security definer
set search_path to 'admin', 'pg_temp'
as $function$
  with wanted as (
    select distinct rip.interface_id, coalesce(cp.privilege_id, rip.privilege_id) as privilege_id
    from admin.role_interface_privilege rip
    join admin.privilege p on p.privilege_id = rip.privilege_id
    join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status = true
    left join admin.privilege cp on p.privilege_code = 'FULL_ACCESS' and cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
    where rip.role_id = p_role_id and rip.status = true and rip.effect = 'ALLOW'
      and admin.fn_effective_organization_application(p_organization_id, ai.application_id)
  )
  select auth.uid() is not null
     and not exists (
       select 1 from wanted w
       where not exists (
         select 1 from admin.fn_effective_interface_privileges(auth.uid(), p_organization_id) c
         where c.interface_id = w.interface_id and c.privilege_id = w.privilege_id
       )
     )
$function$;

-- ============================================================================================
-- PART B: THE ROLE PICKER
-- ============================================================================================
-- This function is introduced by 300000. Dropping its earlier draft is necessary because PostgreSQL cannot add a column to a
-- RETURNS TABLE signature with CREATE OR REPLACE; the transaction restores everything if a later check fails.
drop function if exists wfo.fn_assignable_roles();

create or replace function wfo.fn_assignable_roles()
returns table (
  application_id bigint, application_code text, application_name text,
  role_id bigint, role_code text, role_name text, role_scope text,
  access_preview jsonb
)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if auth.uid() is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not (wfo.fn_can_provision_employee(true) or admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE')) then
    raise exception 'You are not authorized to assign application roles in this organization.' using errcode = '42501';
  end if;
  return query
  select a.application_id, a.application_code::text, a.application_name::text, r.role_id, r.role_code::text, r.role_name::text,
         case when r.organization_id is null then 'global' else 'company' end,
         coalesce((
           select jsonb_agg(jsonb_build_object(
             'interface_id', x.interface_id,
             'interface_code', x.interface_code,
             'interface_name', x.interface_name,
             'privileges', to_jsonb(x.privileges)
           ) order by x.interface_name, x.interface_id)
           from (
             select ai2.interface_id, ai2.interface_code::text, ai2.interface_name::text,
                    array_agg(distinct coalesce(cp.privilege_code, p.privilege_code)::text
                              order by coalesce(cp.privilege_code, p.privilege_code)::text) as privileges
             from admin.role_interface_privilege rip2
             join admin.application_interface ai2 on ai2.interface_id = rip2.interface_id and ai2.application_id = a.application_id and ai2.status = true
             join admin.privilege p on p.privilege_id = rip2.privilege_id
             left join admin.privilege cp on p.privilege_code = 'FULL_ACCESS' and cp.privilege_code in ('CREATE', 'READ', 'UPDATE', 'DELETE')
             where rip2.role_id = r.role_id and rip2.status = true and rip2.effect = 'ALLOW'
               and not exists (
                 select 1
                 from admin.role_interface_privilege deny
                 join admin.privilege dp on dp.privilege_id = deny.privilege_id
                 where deny.role_id = r.role_id and deny.interface_id = rip2.interface_id
                   and deny.status = true and deny.effect = 'DENY'
                   and (dp.privilege_code = 'FULL_ACCESS' or dp.privilege_code = coalesce(cp.privilege_code, p.privilege_code))
               )
             group by ai2.interface_id, ai2.interface_code, ai2.interface_name
           ) x
         ), '[]'::jsonb)
  from admin.application a
  join admin.role_application ra on ra.application_id = a.application_id and ra.status = true
  join admin.role r on r.role_id = ra.role_id and r.status = true
  join admin.organization_role oro on oro.organization_id = v_org and oro.role_id = r.role_id and oro.status = true
  where a.status = true
    and admin.fn_effective_organization_application(v_org, a.application_id)
    and r.role_code <> 'ADMIN'
    and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    and admin.fn_role_within_caller_authority(r.role_id, v_org)
  order by a.application_name, (r.organization_id is null) desc, r.role_name;
end;
$function$;

-- ============================================================================================
-- PART C: IDEMPOTENT CREATE
-- ============================================================================================
alter table wfo.wfo_employee add column if not exists creation_request_id uuid;
create unique index if not exists wfo_employee_creation_request_key on wfo.wfo_employee (organization_id, creation_request_id) where creation_request_id is not null;

-- The replay lookup the Edge Function runs BEFORE it mints an Auth user, so a replay of a "new login" request creates no second account.
create or replace function wfo.fn_employee_by_request(p_client_request_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_row record;
begin
  if auth.uid() is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not wfo.fn_can_provision_employee(false) then
    raise exception 'Not authorized to create an employee.' using errcode = '42501';
  end if;
  if p_client_request_id is null then
    return null;
  end if;
  select e.employee_id, e.employee_number, e.auth_user_id into v_row
  from wfo.wfo_employee e where e.organization_id = v_org and e.creation_request_id = p_client_request_id;
  if not found then
    return null;
  end if;
  return jsonb_build_object('employee_id', v_row.employee_id, 'employee_number', v_row.employee_number,
                            'login_mode', case when v_row.auth_user_id is null then 'none' else 'new' end, 'auth_user_id', v_row.auth_user_id, 'roles_granted', 0, 'replayed', true);
end;
$function$;

-- The browser's version marker for THIS migration: "function not found" is the upgrade-pending state (the screens show it instead of an error).
-- It authorizes nothing and reveals nothing; the answer is only that the objects the Workforce screens call exist.
create or replace function wfo.fn_employee_foundation_ready()
returns boolean
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select to_regprocedure('wfo.fn_assignable_roles()') is not null
     and to_regprocedure('wfo.fn_my_profile()') is not null
     and to_regprocedure('wfo.fn_employee_by_request(uuid)') is not null
     and exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'org_assignable')
$function$;

-- ============================================================================================
-- PART D: EMPLOYEE CREATE -- personal / contact / address, and the rebuilt provisioning workflow
-- ============================================================================================
-- postgres-only. Called by wfo.fn_provision_employee AFTER the employee row exists, in the same transaction. Sensitive sections need the HR
-- privilege that governs them; if the caller supplies one without it the WHOLE creation is refused (a section is never silently dropped).
create or replace function wfo.fn_write_employee_profile(p_organization_id bigint, p_employee_id uuid, p_payload jsonb)
returns void
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_personal  jsonb := p_payload -> 'personal';
  v_contacts  jsonb := coalesce(p_payload -> 'contacts', '[]'::jsonb);
  v_addresses jsonb := coalesce(p_payload -> 'addresses', '[]'::jsonb);
  v_item      jsonb;
  v_first     boolean;
  k           text;
  v_dob       date;
  v_email     text;
  v_usage     text;
  v_value     text;
  v_country   bigint;
  v_org_country bigint := (select o.country_id from admin.organization o where o.organization_id = p_organization_id);
begin
  if v_personal is not null and jsonb_typeof(v_personal) not in ('object', 'null') then
    raise exception 'Personal information must be an object.' using errcode = '23514';
  end if;
  if jsonb_typeof(v_contacts) <> 'array' or jsonb_array_length(v_contacts) > 5 or jsonb_typeof(v_addresses) <> 'array' or jsonb_array_length(v_addresses) > 5 then
    raise exception 'Contacts and addresses must be lists of at most five entries.' using errcode = '23514';
  end if;

  -- personal
  if v_personal is not null and jsonb_typeof(v_personal) = 'object' and exists (select 1 from jsonb_each_text(v_personal) e where btrim(e.value) <> '') then
    for k in select jsonb_object_keys(v_personal) loop
      if k not in ('date_of_birth', 'gender', 'marital_status', 'nationality', 'personal_email', 'personal_phone') then
        raise exception 'Unsupported personal information field "%".', k using errcode = '23514';
      end if;
    end loop;
    if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_PERSONAL']::text[], 'CREATE') then
      raise exception 'You are not authorized to record personal information in this organization.' using errcode = '42501';
    end if;
    v_dob := nullif(btrim(coalesce(v_personal ->> 'date_of_birth', '')), '')::date;
    if v_dob is not null and (v_dob >= current_date or v_dob < date '1900-01-01') then
      raise exception 'Date of birth is not valid.' using errcode = '23514';
    end if;
    v_email := nullif(btrim(coalesce(v_personal ->> 'personal_email', '')), '');
    if v_email is not null and v_email !~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
      raise exception 'Personal email is not valid.' using errcode = '23514';
    end if;
    insert into wfo.wfo_employee_personal (organization_id, employee_id, date_of_birth, gender, marital_status, nationality, personal_email, personal_phone)
    values (p_organization_id, p_employee_id, v_dob,
            nullif(btrim(coalesce(v_personal ->> 'gender', '')), ''), nullif(btrim(coalesce(v_personal ->> 'marital_status', '')), ''),
            nullif(btrim(coalesce(v_personal ->> 'nationality', '')), ''), v_email, nullif(btrim(coalesce(v_personal ->> 'personal_phone', '')), ''));
  end if;

  -- contacts
  v_first := true;
  for v_item in select value from jsonb_array_elements(v_contacts) loop
    if jsonb_typeof(v_item) <> 'object' then raise exception 'A contact must be an object.' using errcode = '23514'; end if;
    for k in select jsonb_object_keys(v_item) loop
      if k not in ('contact_type', 'contact_usage', 'contact_value') then
        raise exception 'Unsupported contact field "%".', k using errcode = '23514';
      end if;
    end loop;
    if upper(coalesce(nullif(btrim(v_item ->> 'contact_type'), ''), 'PHONE')) <> 'PHONE' then
      raise exception 'Only a phone contact can be recorded here.' using errcode = '23514';
    end if;
    v_usage := upper(coalesce(nullif(btrim(v_item ->> 'contact_usage'), ''), 'MOBILE'));
    if v_usage not in ('MOBILE', 'HOME', 'OTHER') then
      raise exception 'A phone contact must be mobile, home or other.' using errcode = '23514';
    end if;
    v_value := btrim(coalesce(v_item ->> 'contact_value', ''));
    if v_value !~ '^\+?[0-9 ().-]{5,32}$' or length(regexp_replace(v_value, '[^0-9]', '', 'g')) not between 5 and 20 then
      raise exception 'A phone number may contain only digits, spaces and + ( ) . - and must have 5 to 20 digits.' using errcode = '23514';
    end if;
    if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
      raise exception 'You are not authorized to record contacts in this organization.' using errcode = '42501';
    end if;
    if exists (select 1 from wfo.wfo_employee_contact c where c.employee_id = p_employee_id and c.contact_type = 'PHONE' and lower(c.contact_value) = lower(v_value)) then
      raise exception 'That phone number is already recorded.' using errcode = '23505';
    end if;
    insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary)
    values (p_organization_id, p_employee_id, 'PHONE', v_usage, v_value, v_first);
    v_first := false;
  end loop;

  -- addresses
  v_first := true;
  for v_item in select value from jsonb_array_elements(v_addresses) loop
    if jsonb_typeof(v_item) <> 'object' then raise exception 'An address must be an object.' using errcode = '23514'; end if;
    for k in select jsonb_object_keys(v_item) loop
      if k not in ('address_type', 'address_line1', 'address_line2', 'city_name', 'postal_code', 'country_id') then
        raise exception 'Unsupported address field "%".', k using errcode = '23514';
      end if;
    end loop;
    if upper(coalesce(nullif(btrim(v_item ->> 'address_type'), ''), 'HOME')) <> 'HOME' then
      raise exception 'Only a home address can be recorded here.' using errcode = '23514';
    end if;
    v_country := coalesce(nullif(btrim(coalesce(v_item ->> 'country_id', '')), '')::bigint, v_org_country);
    if v_country is null or not exists (select 1 from admin.country c where c.country_id = v_country and c.status) then
      raise exception 'An address needs an active country.' using errcode = '23514';
    end if;
    if coalesce(btrim(v_item ->> 'address_line1'), '') = '' or coalesce(btrim(v_item ->> 'city_name'), '') = '' then
      raise exception 'An address needs a first line and a city.' using errcode = '23514';
    end if;
    if length(coalesce(v_item ->> 'address_line1', '')) > 200 or length(coalesce(v_item ->> 'address_line2', '')) > 200
       or length(coalesce(v_item ->> 'city_name', '')) > 100 or length(coalesce(v_item ->> 'postal_code', '')) > 20 then
      raise exception 'An address field is too long.' using errcode = '23514';
    end if;
    if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['WFO_HR_EMP_CONTACT']::text[], 'CREATE') then
      raise exception 'You are not authorized to record addresses in this organization.' using errcode = '42501';
    end if;
    insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, address_line2, city_name, postal_code, country_id, is_primary)
    values (p_organization_id, p_employee_id, 'HOME', btrim(v_item ->> 'address_line1'), nullif(btrim(coalesce(v_item ->> 'address_line2', '')), ''),
            btrim(v_item ->> 'city_name'), nullif(btrim(coalesce(v_item ->> 'postal_code', '')), ''), v_country, v_first);
    v_first := false;
  end loop;
end;
$function$;

-- wfo.fn_provision_employee: REBUILT from the 270000 body. Every change is marked 300000.
create or replace function wfo.fn_provision_employee(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_caller   uuid := auth.uid();
  v_org      bigint := admin.fn_caller_organization_id();
  v_emp_json jsonb := p_payload -> 'employee';
  v_mode     text := coalesce(nullif(btrim(p_payload -> 'login' ->> 'mode'), ''), 'none');
  v_auth     uuid := nullif(p_payload -> 'login' ->> 'auth_user_id', '')::uuid;
  v_login    text := lower(btrim(coalesce(p_payload -> 'login' ->> 'login_email', '')));
  v_access   jsonb := coalesce(p_payload -> 'access', '[]'::jsonb);
  v_entry    record;
  v_profile  bigint;
  v_emp      uuid;
  v_emp_no   text;
  v_assign   jsonb;
  v_rows     integer;
  v_granted  integer := 0;
  v_actor    bigint;
  v_display  text;
  v_req      text := nullif(btrim(p_payload -> 'login' ->> 'request_id'), '');
  v_emp_id   uuid := nullif(p_payload ->> 'employee_id', '')::uuid;
  v_found    record;
  v_client   uuid := nullif(p_payload ->> 'client_request_id', '')::uuid;
  v_replay   record;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if v_mode not in ('none', 'new', 'add') then
    raise exception 'Unsupported login mode.' using errcode = '23514';
  end if;
  if not wfo.fn_can_provision_employee(v_mode <> 'none') then
    raise exception 'Not authorized to create an employee%.', case when v_mode <> 'none' then ' with an application login' else '' end
      using errcode = '42501';
  end if;
  -- IDEMPOTENCY (300000): the browser sends one client_request_id per submission attempt. A REPLAY of a request that already created an
  -- employee returns that employee ('none') or is refused ('new': the Edge Function has just minted an account and deletes it) -- never a duplicate.
  if v_client is not null and v_mode <> 'add' then
    select e.employee_id, e.employee_number, e.auth_user_id into v_replay
    from wfo.wfo_employee e where e.organization_id = v_org and e.creation_request_id = v_client;
    if found then
      if v_mode = 'none' then
        return jsonb_build_object('employee_id', v_replay.employee_id, 'employee_number', v_replay.employee_number,
          'login_mode', case when v_replay.auth_user_id is null then 'none' else 'new' end,
          'auth_user_id', v_replay.auth_user_id, 'roles_granted', 0, 'replayed', true);
      end if;
      raise exception 'This request was already processed.' using errcode = '23505';
    end if;
  end if;
  if v_mode = 'add' and v_emp_id is null then
    raise exception 'An employee is required.' using errcode = '23514';
  end if;
  if v_mode <> 'add' and v_emp_json is null then
    raise exception 'Employee details are required.' using errcode = '23514';
  end if;
  if v_mode = 'none' and jsonb_array_length(v_access) > 0 then
    raise exception 'Application roles require an application login.' using errcode = '23514';
  end if;
  if v_mode <> 'none' and v_auth is null then
    raise exception 'A login identity is required.' using errcode = '23514';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);

  -- ── ORGANIZATION ISOLATION, checked BEFORE anything is written ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e
  loop
    if v_entry.application_id is null or v_entry.role_id is null then
      raise exception 'Every access entry needs an application and a role.' using errcode = '23514';
    end if;
    if not admin.fn_effective_organization_application(v_org, v_entry.application_id) then
      raise exception 'Application % is not provisioned to this organization.', v_entry.application_id using errcode = '42501';
    end if;
    if not exists (
      select 1 from admin.role r
      join admin.role_application ra on ra.role_id = r.role_id and ra.application_id = v_entry.application_id and ra.status = true
      where r.role_id = v_entry.role_id and r.status = true and r.role_code <> 'ADMIN'
        and (r.organization_id = v_org or (r.organization_id is null and r.org_assignable))
    ) then
      raise exception 'Role % cannot be assigned for application % in this organization.', v_entry.role_id, v_entry.application_id using errcode = '42501';
    end if;
    if not exists (select 1 from admin.organization_role oro where oro.organization_id = v_org and oro.role_id = v_entry.role_id and oro.status = true) then
      raise exception 'Role % is not enabled for this organization.', v_entry.role_id using errcode = '42501';
    end if;
    if not admin.fn_role_within_caller_authority(v_entry.role_id, v_org) then
      raise exception 'Role % is beyond your own authority and cannot be granted.', v_entry.role_id using errcode = '42501';
    end if;
  end loop;

  -- ── LOGIN ──
  if v_mode = 'new' then
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    -- PROVENANCE (270000): only an Auth user the provision-employee Edge Function minted for THIS call, for THIS caller,
    -- moments ago and still unlinked. A crafted call cannot adopt an arbitrary existing Auth user.
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_emp_json ->> 'preferred_name', '')), ''), btrim(coalesce(v_emp_json ->> 'first_name', '') || ' ' || coalesce(v_emp_json ->> 'last_name', '')));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_emp_json ->> 'work_email', v_emp_json ->> 'work_email',
      v_display, v_emp_json ->> 'first_name', v_emp_json ->> 'last_name', v_emp_json ->> 'work_phone', 'ACTIVE'
    );
  elsif v_mode = 'add' then
    -- Add Login: the employee record is PRESERVED (locked, never duplicated) and the freshly minted identity is linked to
    -- it. The employee must belong to the caller's ACTIVE organization, have no login yet and not be terminated.
    if v_login = '' then
      raise exception 'A login email is required.' using errcode = '23514';
    end if;
    select e.employee_id, e.auth_user_id, e.employment_status, e.first_name, e.last_name, e.preferred_name, e.work_email, e.work_phone
      into v_found
    from wfo.wfo_employee e
    where e.employee_id = v_emp_id and e.organization_id = v_org
    for update;
    if not found then
      raise exception 'Employee not found in this organization.' using errcode = 'P0002';
    end if;
    if v_found.auth_user_id is not null then
      raise exception 'That employee already has a login.' using errcode = '23505';
    end if;
    if v_found.employment_status = 'terminated' then
      raise exception 'A terminated employee cannot be given a login.' using errcode = '23514';
    end if;
    perform wfo.fn_assert_login_provenance(v_auth, v_req);
    if exists (select 1 from admin.app_user au where au.auth_user_id = v_auth) then
      raise exception 'That login identity is already linked to an app user.' using errcode = '23505';
    end if;
    v_display := coalesce(nullif(btrim(coalesce(v_found.preferred_name, '')), ''), btrim(v_found.first_name || ' ' || v_found.last_name));
    v_profile := admin.fn_create_login_profile(
      v_auth, v_org, v_login, v_found.work_email, v_found.work_email,
      v_display, v_found.first_name, v_found.last_name, v_found.work_phone, 'ACTIVE'
    );
  end if;

  -- ── EMPLOYEE ──
  if v_mode = 'add' then
    -- Auth UUID is the login link. app_user_id is transitional legacy compatibility and this path never writes it.
    update wfo.wfo_employee set auth_user_id = v_auth where employee_id = v_emp_id and organization_id = v_org;
    v_emp := v_emp_id;
  else
    v_emp := wfo.fn_create_employee_record(v_org, case when v_mode = 'none' then null else v_auth end,
                                            null, v_emp_json);
    -- 300000: personal information, contacts and addresses, in the SAME transaction (a refusal rolls the employee back with them)
    perform wfo.fn_write_employee_profile(v_org, v_emp, p_payload);
    if v_client is not null then
      update wfo.wfo_employee set creation_request_id = v_client where employee_id = v_emp and organization_id = v_org;
    end if;
  end if;
  select e.employee_number into v_emp_no from wfo.wfo_employee e where e.employee_id = v_emp;

  -- ── ROLES, through the one materialization routine; every requested role must actually exist afterwards ──
  for v_entry in
    select distinct (e ->> 'application_id')::bigint as application_id, (e ->> 'role_id')::bigint as role_id
    from jsonb_array_elements(v_access) e order by 1, 2
  loop
    v_assign := admin.fn_assign_access(array[v_profile], array[v_org], v_entry.role_id);
    v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
    if v_rows > 0 then
      insert into admin.access_change_audit
        (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id,
         previous_role_ids, resulting_role_ids, rows_created)
      values ('ASSIGN', v_actor, v_profile, v_caller, v_auth, v_org, v_entry.role_id, '{}', array[v_entry.role_id], v_rows);
    end if;
    if not exists (select 1 from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.role_id = v_entry.role_id and ur.status = true) then
      raise exception 'Role % could not be granted for application %.', v_entry.role_id, v_entry.application_id;
    end if;
    v_granted := v_granted + 1;
  end loop;

  -- ── THE CREATOR'S PASSWORD IS ALREADY SET (270000) -- so its authority is decided HERE, in the transaction ──
  -- The Edge Function created the account WITH the creator-typed password. The strict-dominance rule (240000: a creator must
  -- hold strictly more than the person they are creating, or they could sign in as them) is evaluated against the access
  -- just granted; a refusal raises, the whole transaction rolls back, and the Edge Function deletes the account it created.
  if v_mode in ('new', 'add') then
    if not admin.fn_can_reset_user_credentials(v_profile) then
      raise exception 'You cannot create this login: its access would equal or exceed your own, or you may not manage users in this organization.' using errcode = '42501';
    end if;
    insert into admin.user_activation_event (app_user_id, event_type, metadata)
    values (v_profile, 'PASSWORD_SET_BY_ADMIN', jsonb_build_object(
      'actor_user_id', v_actor, 'actor_auth_user_id', v_caller, 'must_change_password', true, 'via', 'provision-employee', 'request_id', v_req));
  end if;

  return jsonb_build_object(
    'employee_id', v_emp,
    'employee_number', v_emp_no,
    'login_mode', v_mode,
    'auth_user_id', case when v_mode = 'none' then null else v_auth end,
    'roles_granted', v_granted
  );
end;
$function$;

-- ============================================================================================
-- PART E: AN EXISTING EMPLOYEE'S ACCESS, by Auth UUID
-- ============================================================================================
create or replace function wfo.fn_employee_access(p_employee_id uuid)
returns table (application_id bigint, application_code text, application_name text, role_id bigint, role_code text, role_name text, role_scope text, can_change boolean)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_auth uuid;
  v_profile bigint;
  v_can boolean;
begin
  if auth.uid() is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'READ') then
    raise exception 'You are not authorized to view application access in this organization.' using errcode = '42501';
  end if;
  select e.auth_user_id into v_auth from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org;
  if not found then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if v_auth is null then
    return;
  end if;
  v_profile := admin.fn_legacy_user_id_for(v_auth);
  v_can := v_profile is not null
       and admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE')
       and admin.fn_can_reset_user_credentials(v_profile);
  return query
  select distinct a.application_id, a.application_code::text, a.application_name::text, r.role_id, r.role_code::text, r.role_name::text,
         case when r.organization_id is null then 'global' else 'company' end, coalesce(v_can, false)
  from admin.user_role ur
  join admin.role r on r.role_id = ur.role_id
  join admin.application a on a.application_id = ur.application_id
  where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true
  order by 3, 6;
end;
$function$;

create or replace function wfo.fn_grant_employee_role(p_employee_id uuid, p_application_id bigint, p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_auth uuid;
  v_status text;
  v_profile bigint;
  v_actor bigint;
  v_before bigint[];
  v_after bigint[];
  v_assign jsonb;
  v_rows integer;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'You are not authorized to change application access in this organization.' using errcode = '42501';
  end if;
  select e.auth_user_id, e.employment_status into v_auth, v_status
  from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org for update;
  if not found then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if v_auth is null then
    raise exception 'That employee has no login; add one first.' using errcode = '23514';
  end if;
  if v_status = 'terminated' then
    raise exception 'A terminated employee''s access cannot be changed.' using errcode = '23514';
  end if;
  if v_auth = v_caller then
    raise exception 'You cannot change your own application access.' using errcode = '42501';
  end if;
  -- the SAME rules as creation: provisioned application, enabled role, explicitly assignable global role or own company role, within the caller's authority
  if not exists (select 1 from wfo.fn_assignable_roles() ar where ar.application_id = p_application_id and ar.role_id = p_role_id) then
    raise exception 'Role % cannot be assigned for application % in this organization.', p_role_id, p_application_id using errcode = '42501';
  end if;
  v_profile := admin.fn_legacy_user_id_for(v_auth);
  if v_profile is null then
    raise exception 'That login has no profile record and its access cannot be changed here.' using errcode = '23514';
  end if;
  v_actor := admin.fn_legacy_user_id_for(v_caller);
  v_before := coalesce((select array_agg(distinct ur.role_id order by ur.role_id) from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true), '{}');
  v_assign := admin.fn_assign_access(array[v_profile], array[v_org], p_role_id);
  v_rows := coalesce((v_assign ->> 'rows_created')::integer, 0);
  v_after := coalesce((select array_agg(distinct ur.role_id order by ur.role_id) from admin.user_role ur where ur.auth_user_id = v_auth and ur.organization_id = v_org and ur.status = true), '{}');
  if not (p_role_id = any(v_after)) then
    raise exception 'Role % could not be granted.', p_role_id;
  end if;
  -- The role has materialized inside this transaction. Re-run strict dominance against the target's COMPLETE resulting access;
  -- a role that would make the employee a peer or superior raises here and the grant rolls back.
  if not admin.fn_can_reset_user_credentials(v_profile) then
    raise exception 'Role % would make this login equal or exceed your own authority and cannot be granted.', p_role_id using errcode = '42501';
  end if;
  if v_rows > 0 then
    insert into admin.access_change_audit
      (action, actor_user_id, target_user_id, actor_auth_user_id, target_auth_user_id, organization_id, role_id, previous_role_ids, resulting_role_ids, rows_created)
    values ('ASSIGN', v_actor, v_profile, v_caller, v_auth, v_org, p_role_id, v_before, v_after, v_rows);
  end if;
  return jsonb_build_object('employee_id', p_employee_id, 'role_id', p_role_id, 'rows_created', v_rows, 'role_ids', to_jsonb(v_after));
end;
$function$;

create or replace function wfo.fn_revoke_employee_role(p_employee_id uuid, p_role_id bigint)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_caller uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_auth uuid;
  v_profile bigint;
  v_result jsonb;
begin
  if v_caller is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMP_LOGIN']::text[], 'UPDATE') then
    raise exception 'You are not authorized to change application access in this organization.' using errcode = '42501';
  end if;
  select e.auth_user_id into v_auth from wfo.wfo_employee e where e.employee_id = p_employee_id and e.organization_id = v_org for update;
  if not found then
    raise exception 'Employee not found in this organization.' using errcode = 'P0002';
  end if;
  if v_auth is null then
    raise exception 'That employee has no login.' using errcode = '23514';
  end if;
  v_profile := admin.fn_legacy_user_id_for(v_auth);
  -- STRICT DOMINANCE (240000): you may not strip access from someone whose access equals or exceeds your own, or your own.
  if v_profile is null or not admin.fn_can_reset_user_credentials(v_profile) then
    raise exception 'You cannot change the access of this login: it equals or exceeds your own, or you may not manage users in this organization.' using errcode = '42501';
  end if;
  v_result := admin.fn_remove_access(v_profile, v_org, p_role_id);   -- audits itself
  return jsonb_build_object('employee_id', p_employee_id, 'role_id', p_role_id, 'rows_deactivated', coalesce((v_result ->> 'rows_deactivated')::integer, 0));
end;
$function$;

-- ============================================================================================
-- PART F: MY PROFILE -- Auth UUID, ACTIVE organization, guarded, explicit fields only
-- ============================================================================================
create or replace function wfo.fn_my_profile()
returns jsonb
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_uid uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  e record;
  v_personal boolean; v_contact boolean; v_skill boolean; v_cert boolean; v_doc boolean;
begin
  if v_uid is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PROFILE']::text[], 'READ') then
    raise exception 'You are not authorized to view My Profile in this organization.' using errcode = '42501';
  end if;
  select emp.* into e from wfo.wfo_employee emp
  where emp.auth_user_id = v_uid and emp.organization_id = v_org and emp.employment_status <> 'terminated'
  order by emp.created_at desc limit 1;
  if not found then
    return null;
  end if;
  v_personal := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PERSONAL']::text[], 'READ');
  v_contact  := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CONTACT']::text[], 'READ');
  v_skill    := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_SKILL']::text[], 'READ');
  v_cert     := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CERTIFICATION']::text[], 'READ');
  v_doc      := admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_RESUME']::text[], 'READ');

  return jsonb_build_object(
    'organization', (select jsonb_build_object('organization_id', o.organization_id, 'name', o.organization_name) from admin.organization o where o.organization_id = v_org),
    'summary', jsonb_build_object(
      'employee_id', e.employee_id, 'employee_number', e.employee_number, 'first_name', e.first_name, 'middle_name', e.middle_name, 'last_name', e.last_name,
      'preferred_name', e.preferred_name, 'work_email', e.work_email, 'work_phone', e.work_phone, 'title', e.title, 'employment_status', e.employment_status,
      'login_status', case when e.auth_user_id is not null then 'linked' else 'not_provisioned' end,
      'profile_image_path', e.profile_image_path, 'profile_image_updated_at', e.profile_image_updated_at),
    'employment', jsonb_build_object(
      'employment_type', e.employment_type, 'employment_status', e.employment_status, 'hire_date', e.hire_date,
      'work_location_name', (select l.location_name from admin.organization_location l where l.id = e.work_location_id and l.organization_id = v_org),
      'work_location_text', e.work_location),
    'manager', (select jsonb_build_object('employee_id', m.employee_id, 'name', btrim(m.first_name || ' ' || m.last_name), 'title', m.title)
                from wfo.wfo_employee m where m.employee_id = e.manager_employee_id and m.organization_id = v_org),
    'department', (select jsonb_build_object('department_id', d.department_id, 'name', d.department_name)
                   from wfo.wfo_department d where d.department_id = e.department_id and d.organization_id = v_org),
    'job', (select jsonb_build_object('job_id', j.job_id, 'title', j.job_title) from wfo.wfo_job j where j.job_id = e.job_id and j.organization_id = v_org),
    'personal', case when v_personal then
      (select jsonb_build_object('date_of_birth', p.date_of_birth, 'gender', p.gender, 'marital_status', p.marital_status, 'nationality', p.nationality,
                                 'personal_email', p.personal_email, 'personal_phone', p.personal_phone)
       from wfo.wfo_employee_personal p where p.employee_id = e.employee_id and p.organization_id = v_org) end,
    'contacts', case when v_contact then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_contact_id', c.employee_contact_id, 'contact_type', c.contact_type, 'contact_usage', c.contact_usage,
                                           'contact_value', c.contact_value, 'is_primary', c.is_primary) order by c.is_primary desc, c.contact_value)
       from wfo.wfo_employee_contact c where c.employee_id = e.employee_id and c.organization_id = v_org and c.status), '[]'::jsonb) end,
    'addresses', case when v_contact then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_address_id', a.employee_address_id, 'address_type', a.address_type, 'address_line1', a.address_line1,
                                           'address_line2', a.address_line2, 'city_name', a.city_name, 'postal_code', a.postal_code, 'country_id', a.country_id, 'is_primary', a.is_primary)
                        order by a.is_primary desc, a.address_line1)
       from wfo.wfo_employee_address a where a.employee_id = e.employee_id and a.organization_id = v_org and a.status), '[]'::jsonb) end,
    'projects', coalesce(
      (select jsonb_agg(jsonb_build_object('project_id', pr.project_id, 'project_code', pr.project_code, 'project_name', pr.project_name,
                                           'client_name', pr.client_name, 'status', pr.status, 'start_date', pr.start_date, 'end_date', pr.end_date)
                        order by pr.project_name)
       from wfo.wfo_employee_project ep
       join wfo.wfo_project pr on pr.project_id = ep.project_id and pr.organization_id = ep.organization_id
       where ep.employee_id = e.employee_id and ep.organization_id = v_org), '[]'::jsonb),
    'skills', case when v_skill then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_skill_id', s.employee_skill_id, 'skill_id', s.skill_id, 'skill_name', k.skill_name,
                                           'proficiency_level', s.proficiency_level, 'is_verified', s.is_verified) order by k.skill_name)
       from wfo.wfo_employee_skill s left join wfo.wfo_skill k on k.skill_id = s.skill_id
       where s.employee_id = e.employee_id and s.organization_id = v_org), '[]'::jsonb) end,
    'certifications', case when v_cert then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_certification_id', c.employee_certification_id, 'certification_name', c.certification_name,
                                           'issuing_authority', c.issuing_authority, 'credential_id', c.credential_id, 'issue_date', c.issue_date,
                                           'expiry_date', c.expiry_date, 'is_verified', c.is_verified) order by c.issue_date desc nulls last, c.certification_name)
       from wfo.wfo_employee_certification c where c.employee_id = e.employee_id and c.organization_id = v_org and c.status), '[]'::jsonb) end,
    'documents', case when v_doc then coalesce(
      (select jsonb_agg(jsonb_build_object('employee_document_id', d2.employee_document_id, 'document_type', d2.document_type, 'file_name', d2.file_name,
                                           'storage_path', d2.storage_path, 'uploaded_at', d2.uploaded_at) order by d2.document_type)
       from wfo.wfo_employee_document d2 where d2.employee_id = e.employee_id and d2.organization_id = v_org and d2.status), '[]'::jsonb) end,
    'permissions', jsonb_build_object(
      'profile_update', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PROFILE']::text[], 'UPDATE'),
      'personal_read', v_personal, 'personal_update', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PERSONAL']::text[], 'UPDATE'),
      'contact_read', v_contact, 'contact_update', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CONTACT']::text[], 'UPDATE'),
      'skill_read', v_skill, 'skill_write', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_SKILL']::text[], 'CREATE'),
      'certification_read', v_cert, 'certification_write', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CERTIFICATION']::text[], 'CREATE'),
      'resume_read', v_doc, 'resume_write', admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_RESUME']::text[], 'CREATE'))
  );
end;
$function$;

-- The employee may change ONLY what is listed here. Any other key -- at any level -- is refused BY NAME with 42501, whatever the grants.
create or replace function wfo.fn_update_my_profile(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_uid uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_emp record;
  v_sec jsonb;
  v_item jsonb;
  v_id uuid;
  k text;
  v_email text;
  v_value text;
  v_country bigint;
  v_org_country bigint := (select o.country_id from admin.organization o where o.organization_id = admin.fn_caller_organization_id());
begin
  if v_uid is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'A profile update must be an object.' using errcode = '23514';
  end if;
  for k in select jsonb_object_keys(p_payload) loop
    if k not in ('employee', 'personal', 'contacts', 'addresses') then
      raise exception 'The field "%" cannot be changed from My Profile.', k using errcode = '42501';
    end if;
  end loop;
  select emp.employee_id, emp.employment_status into v_emp from wfo.wfo_employee emp
  where emp.auth_user_id = v_uid and emp.organization_id = v_org and emp.employment_status <> 'terminated'
  order by emp.created_at desc limit 1 for update;
  if not found then
    raise exception 'No employee record is linked to your sign-in in this organization.' using errcode = 'P0002';
  end if;

  -- employee: two fields
  if p_payload ? 'employee' then
    v_sec := p_payload -> 'employee';
    if jsonb_typeof(v_sec) <> 'object' then raise exception 'The employee section must be an object.' using errcode = '23514'; end if;
    for k in select jsonb_object_keys(v_sec) loop
      if k not in ('preferred_name', 'work_phone') then
        raise exception 'The field "%" cannot be changed from My Profile.', k using errcode = '42501';
      end if;
    end loop;
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PROFILE']::text[], 'UPDATE') then
      raise exception 'You are not authorized to change your profile in this organization.' using errcode = '42501';
    end if;
    if length(coalesce(v_sec ->> 'preferred_name', '')) > 100 or length(coalesce(v_sec ->> 'work_phone', '')) > 40 then
      raise exception 'A profile field is too long.' using errcode = '23514';
    end if;
    update wfo.wfo_employee
       set preferred_name = case when v_sec ? 'preferred_name' then nullif(btrim(v_sec ->> 'preferred_name'), '') else preferred_name end,
           work_phone     = case when v_sec ? 'work_phone' then nullif(btrim(v_sec ->> 'work_phone'), '') else work_phone end
     where employee_id = v_emp.employee_id and organization_id = v_org;
  end if;

  -- personal: four fields (date of birth and gender are identity data and stay with HR)
  if p_payload ? 'personal' then
    v_sec := p_payload -> 'personal';
    if jsonb_typeof(v_sec) <> 'object' then raise exception 'The personal section must be an object.' using errcode = '23514'; end if;
    for k in select jsonb_object_keys(v_sec) loop
      if k not in ('marital_status', 'nationality', 'personal_email', 'personal_phone') then
        raise exception 'The field "%" cannot be changed from My Profile.', k using errcode = '42501';
      end if;
    end loop;
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PERSONAL']::text[], 'UPDATE') then
      raise exception 'You are not authorized to change your personal information in this organization.' using errcode = '42501';
    end if;
    v_email := nullif(btrim(coalesce(v_sec ->> 'personal_email', '')), '');
    if v_email is not null and v_email !~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' then
      raise exception 'Personal email is not valid.' using errcode = '23514';
    end if;
    if not exists (select 1 from wfo.wfo_employee_personal p where p.employee_id = v_emp.employee_id and p.organization_id = v_org) then
      insert into wfo.wfo_employee_personal (organization_id, employee_id) values (v_org, v_emp.employee_id);
    end if;
    update wfo.wfo_employee_personal
       set marital_status = case when v_sec ? 'marital_status' then nullif(btrim(v_sec ->> 'marital_status'), '') else marital_status end,
           nationality    = case when v_sec ? 'nationality' then nullif(btrim(v_sec ->> 'nationality'), '') else nationality end,
           personal_email = case when v_sec ? 'personal_email' then v_email else personal_email end,
           personal_phone = case when v_sec ? 'personal_phone' then nullif(btrim(v_sec ->> 'personal_phone'), '') else personal_phone end
     where employee_id = v_emp.employee_id and organization_id = v_org;
  end if;

  -- contacts: change the VALUE of one of your own contacts, or add a personal phone
  if p_payload ? 'contacts' then
    if jsonb_typeof(p_payload -> 'contacts') <> 'array' or jsonb_array_length(p_payload -> 'contacts') > 5 then
      raise exception 'Contacts must be a list of at most five entries.' using errcode = '23514';
    end if;
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CONTACT']::text[], 'UPDATE') then
      raise exception 'You are not authorized to change your contacts in this organization.' using errcode = '42501';
    end if;
    for v_item in select value from jsonb_array_elements(p_payload -> 'contacts') loop
      if jsonb_typeof(v_item) <> 'object' then raise exception 'A contact must be an object.' using errcode = '23514'; end if;
      for k in select jsonb_object_keys(v_item) loop
        if k not in ('employee_contact_id', 'contact_value') then
          raise exception 'The field "%" cannot be changed from My Profile.', k using errcode = '42501';
        end if;
      end loop;
      v_value := btrim(coalesce(v_item ->> 'contact_value', ''));
      if v_value !~ '^\+?[0-9 ().-]{5,32}$' or length(regexp_replace(v_value, '[^0-9]', '', 'g')) not between 5 and 20 then
        raise exception 'A phone number may contain only digits, spaces and + ( ) . - and must have 5 to 20 digits.' using errcode = '23514';
      end if;
      v_id := nullif(v_item ->> 'employee_contact_id', '')::uuid;
      if v_id is not null then
        -- only a PHONE contact of the caller's own, and only its VALUE (an EMAIL contact keeps its own, stricter pattern and is HR's)
        update wfo.wfo_employee_contact set contact_value = v_value
         where employee_contact_id = v_id and employee_id = v_emp.employee_id and organization_id = v_org and contact_type = 'PHONE' and status;
        if not found then raise exception 'That contact was not found.' using errcode = 'P0002'; end if;
      else
        if exists (select 1 from wfo.wfo_employee_contact c where c.employee_id = v_emp.employee_id and c.contact_type = 'PHONE' and lower(c.contact_value) = lower(v_value)) then
          raise exception 'That phone number is already recorded.' using errcode = '23505';
        end if;
        insert into wfo.wfo_employee_contact (organization_id, employee_id, contact_type, contact_usage, contact_value, is_primary)
        values (v_org, v_emp.employee_id, 'PHONE', 'MOBILE', v_value,
                not exists (select 1 from wfo.wfo_employee_contact c where c.employee_id = v_emp.employee_id and c.contact_type = 'PHONE' and c.is_primary));
      end if;
    end loop;
  end if;

  -- addresses: change one of your own, or add a home address
  if p_payload ? 'addresses' then
    if jsonb_typeof(p_payload -> 'addresses') <> 'array' or jsonb_array_length(p_payload -> 'addresses') > 5 then
      raise exception 'Addresses must be a list of at most five entries.' using errcode = '23514';
    end if;
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CONTACT']::text[], 'UPDATE') then
      raise exception 'You are not authorized to change your addresses in this organization.' using errcode = '42501';
    end if;
    for v_item in select value from jsonb_array_elements(p_payload -> 'addresses') loop
      if jsonb_typeof(v_item) <> 'object' then raise exception 'An address must be an object.' using errcode = '23514'; end if;
      for k in select jsonb_object_keys(v_item) loop
        if k not in ('employee_address_id', 'address_line1', 'address_line2', 'city_name', 'postal_code', 'country_id') then
          raise exception 'The field "%" cannot be changed from My Profile.', k using errcode = '42501';
        end if;
      end loop;
      v_country := nullif(btrim(coalesce(v_item ->> 'country_id', '')), '')::bigint;
      if v_country is not null and not exists (select 1 from admin.country c where c.country_id = v_country and c.status) then
        raise exception 'An address needs an active country.' using errcode = '23514';
      end if;
      if coalesce(btrim(v_item ->> 'address_line1'), '') = '' or coalesce(btrim(v_item ->> 'city_name'), '') = '' then
        raise exception 'An address needs a first line and a city.' using errcode = '23514';
      end if;
      if length(coalesce(v_item ->> 'address_line1', '')) > 200 or length(coalesce(v_item ->> 'address_line2', '')) > 200
         or length(coalesce(v_item ->> 'city_name', '')) > 100 or length(coalesce(v_item ->> 'postal_code', '')) > 20 then
        raise exception 'An address field is too long.' using errcode = '23514';
      end if;
      v_id := nullif(v_item ->> 'employee_address_id', '')::uuid;
      if v_id is not null then
        update wfo.wfo_employee_address
           set address_line1 = btrim(v_item ->> 'address_line1'), address_line2 = nullif(btrim(coalesce(v_item ->> 'address_line2', '')), ''),
               city_name = btrim(v_item ->> 'city_name'), postal_code = nullif(btrim(coalesce(v_item ->> 'postal_code', '')), ''),
               country_id = coalesce(v_country, country_id)
         where employee_address_id = v_id and employee_id = v_emp.employee_id and organization_id = v_org and status;
        if not found then raise exception 'That address was not found.' using errcode = 'P0002'; end if;
      else
        if coalesce(v_country, v_org_country) is null then
          raise exception 'An address needs an active country.' using errcode = '23514';
        end if;
        insert into wfo.wfo_employee_address (organization_id, employee_id, address_type, address_line1, address_line2, city_name, postal_code, country_id, is_primary)
        values (v_org, v_emp.employee_id, 'HOME', btrim(v_item ->> 'address_line1'), nullif(btrim(coalesce(v_item ->> 'address_line2', '')), ''),
                btrim(v_item ->> 'city_name'), nullif(btrim(coalesce(v_item ->> 'postal_code', '')), ''), coalesce(v_country, v_org_country),
                not exists (select 1 from wfo.wfo_employee_address a where a.employee_id = v_emp.employee_id and a.organization_id = v_org and a.is_primary));
      end if;
    end loop;
  end if;

  return wfo.fn_my_profile();     -- the AUTHORITATIVE persisted values, so the screen shows exactly what the database holds
end;
$function$;

-- Skills and certifications: the employee adds and edits their OWN, never verifies. The employee, the organization and the verification flag are
-- never inputs.
create or replace function wfo.fn_save_my_skill(p_skill_id uuid, p_proficiency integer)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_uid uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_emp uuid;
  v_row record;
begin
  if v_uid is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_SKILL']::text[], 'CREATE') then
    raise exception 'You are not authorized to change your skills in this organization.' using errcode = '42501';
  end if;
  if p_skill_id is null or (p_proficiency is not null and (p_proficiency < 1 or p_proficiency > 5)) then
    raise exception 'A skill and a proficiency between 1 and 5 are required.' using errcode = '23514';
  end if;
  select emp.employee_id into v_emp from wfo.wfo_employee emp
  where emp.auth_user_id = v_uid and emp.organization_id = v_org and emp.employment_status <> 'terminated' order by emp.created_at desc limit 1;
  if v_emp is null then
    raise exception 'No employee record is linked to your sign-in in this organization.' using errcode = 'P0002';
  end if;
  if not exists (select 1 from wfo.wfo_skill k where k.skill_id = p_skill_id and k.organization_id = v_org) then
    raise exception 'That skill is not available in this organization.' using errcode = '23514';
  end if;
  select s.employee_skill_id, s.is_verified into v_row from wfo.wfo_employee_skill s
  where s.employee_id = v_emp and s.organization_id = v_org and s.skill_id = p_skill_id for update;
  if found then
    if v_row.is_verified then
      raise exception 'A verified skill can only be changed by HR.' using errcode = '42501';
    end if;
    update wfo.wfo_employee_skill set proficiency_level = p_proficiency where employee_skill_id = v_row.employee_skill_id;
  else
    insert into wfo.wfo_employee_skill (organization_id, employee_id, skill_id, proficiency_level, is_verified) values (v_org, v_emp, p_skill_id, p_proficiency, false);
  end if;
  return wfo.fn_my_profile();
end;
$function$;

create or replace function wfo.fn_save_my_certification(p_certification_id uuid, p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_uid uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_emp uuid;
  v_row record;
  k text;
  v_issue date;
  v_expiry date;
begin
  if v_uid is null or v_org is null then
    raise exception 'No active organization for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'You must change your temporary password before using this service.' using errcode = '42501', hint = 'must_change_password';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_CERTIFICATION']::text[], 'CREATE') then
    raise exception 'You are not authorized to change your certifications in this organization.' using errcode = '42501';
  end if;
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'A certification must be an object.' using errcode = '23514';
  end if;
  for k in select jsonb_object_keys(p_payload) loop
    if k not in ('certification_name', 'issuing_authority', 'credential_id', 'issue_date', 'expiry_date') then
      raise exception 'The field "%" cannot be changed from My Profile.', k using errcode = '42501';   -- includes is_verified, employee_id, organization_id
    end if;
  end loop;
  if coalesce(btrim(p_payload ->> 'certification_name'), '') = '' or length(p_payload ->> 'certification_name') > 200 then
    raise exception 'A certification needs a name of at most 200 characters.' using errcode = '23514';
  end if;
  v_issue := nullif(btrim(coalesce(p_payload ->> 'issue_date', '')), '')::date;
  v_expiry := nullif(btrim(coalesce(p_payload ->> 'expiry_date', '')), '')::date;
  if v_issue is not null and v_expiry is not null and v_expiry < v_issue then
    raise exception 'The expiry date cannot be before the issue date.' using errcode = '23514';
  end if;
  select emp.employee_id into v_emp from wfo.wfo_employee emp
  where emp.auth_user_id = v_uid and emp.organization_id = v_org and emp.employment_status <> 'terminated' order by emp.created_at desc limit 1;
  if v_emp is null then
    raise exception 'No employee record is linked to your sign-in in this organization.' using errcode = 'P0002';
  end if;
  if p_certification_id is null then
    insert into wfo.wfo_employee_certification (organization_id, employee_id, certification_name, issuing_authority, credential_id, issue_date, expiry_date, is_verified)
    values (v_org, v_emp, btrim(p_payload ->> 'certification_name'), nullif(btrim(coalesce(p_payload ->> 'issuing_authority', '')), ''),
            nullif(btrim(coalesce(p_payload ->> 'credential_id', '')), ''), v_issue, v_expiry, false);
  else
    select c.employee_certification_id, c.is_verified into v_row from wfo.wfo_employee_certification c
    where c.employee_certification_id = p_certification_id and c.employee_id = v_emp and c.organization_id = v_org for update;
    if not found then
      raise exception 'That certification was not found.' using errcode = 'P0002';
    end if;
    if v_row.is_verified then
      raise exception 'A verified certification can only be changed by HR.' using errcode = '42501';
    end if;
    update wfo.wfo_employee_certification
       set certification_name = btrim(p_payload ->> 'certification_name'), issuing_authority = nullif(btrim(coalesce(p_payload ->> 'issuing_authority', '')), ''),
           credential_id = nullif(btrim(coalesce(p_payload ->> 'credential_id', '')), ''), issue_date = v_issue, expiry_date = v_expiry
     where employee_certification_id = p_certification_id;
  end if;
  return wfo.fn_my_profile();
end;
$function$;

-- wfo.fn_my_profile_summary: REBUILT from the 110100 body (same signature and columns; only the WHERE changes).
create or replace function wfo.fn_my_profile_summary()
returns table (
  employee_id uuid,
  first_name text,
  last_name text,
  employee_number text,
  work_email text,
  title text,
  employment_status text,
  department_name text,
  job_title text,
  manager_name text,
  profile_image_path text,
  profile_image_updated_at timestamptz
)
language sql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
  select
    e.employee_id, e.first_name, e.last_name, e.employee_number, e.work_email, e.title, e.employment_status,
    d.department_name, j.job_title,
    case when m.employee_id is not null then m.first_name || ' ' || m.last_name else null end,
    e.profile_image_path, e.profile_image_updated_at
  from wfo.wfo_employee e
  left join wfo.wfo_department d on d.department_id = e.department_id
  left join wfo.wfo_job j on j.job_id = e.job_id
  left join wfo.wfo_employee m on m.employee_id = e.manager_employee_id
  -- 300000: keyed by the AUTH UUID and the ACTIVE organization (it used the numeric profile id and returned a row for EVERY organization the
  -- person is an employee in), and empty for a session that must still change its temporary password.
  where e.auth_user_id = auth.uid()
    and e.organization_id = admin.fn_caller_organization_id()
    and e.employment_status <> 'terminated'
    and not admin.fn_session_must_change_password()
  order by e.created_at desc
  limit 1;
$function$;

-- ============================================================================================
-- PART G: EXPLICIT REVOKE / GRANT
-- ============================================================================================
revoke all on function admin.fn_set_role_org_assignable(bigint, boolean)   from public, anon, authenticated, service_role;
revoke all on function admin.fn_role_within_caller_authority(bigint, bigint) from public, anon, authenticated, service_role;
revoke all on function wfo.fn_assignable_roles()                            from public, anon, authenticated, service_role;
revoke all on function wfo.fn_employee_by_request(uuid)                     from public, anon, authenticated, service_role;
revoke all on function wfo.fn_employee_foundation_ready()                   from public, anon, authenticated, service_role;
revoke all on function wfo.fn_write_employee_profile(bigint, uuid, jsonb)   from public, anon, authenticated, service_role;
revoke all on function wfo.fn_employee_access(uuid)                         from public, anon, authenticated, service_role;
revoke all on function wfo.fn_grant_employee_role(uuid, bigint, bigint)     from public, anon, authenticated, service_role;
revoke all on function wfo.fn_revoke_employee_role(uuid, bigint)            from public, anon, authenticated, service_role;
revoke all on function wfo.fn_my_profile()                                  from public, anon, authenticated, service_role;
revoke all on function wfo.fn_update_my_profile(jsonb)                      from public, anon, authenticated, service_role;
revoke all on function wfo.fn_save_my_skill(uuid, integer)                  from public, anon, authenticated, service_role;
revoke all on function wfo.fn_save_my_certification(uuid, jsonb)            from public, anon, authenticated, service_role;
revoke all on function wfo.fn_provision_employee(jsonb)                     from public, anon, authenticated, service_role;
revoke all on function wfo.fn_my_profile_summary()                          from public, anon, authenticated, service_role;
grant  execute on function admin.fn_role_within_caller_authority(bigint, bigint) to postgres;
grant  execute on function wfo.fn_write_employee_profile(bigint, uuid, jsonb)   to postgres;
grant  execute on function admin.fn_set_role_org_assignable(bigint, boolean)   to authenticated, postgres;
grant  execute on function wfo.fn_assignable_roles()                            to authenticated, postgres;
grant  execute on function wfo.fn_employee_by_request(uuid)                     to authenticated, postgres;
grant  execute on function wfo.fn_employee_foundation_ready()                   to authenticated, postgres;
grant  execute on function wfo.fn_employee_access(uuid)                         to authenticated, postgres;
grant  execute on function wfo.fn_grant_employee_role(uuid, bigint, bigint)     to authenticated, postgres;
grant  execute on function wfo.fn_revoke_employee_role(uuid, bigint)            to authenticated, postgres;
grant  execute on function wfo.fn_my_profile()                                  to authenticated, postgres;
grant  execute on function wfo.fn_update_my_profile(jsonb)                      to authenticated, postgres;
grant  execute on function wfo.fn_save_my_skill(uuid, integer)                  to authenticated, postgres;
grant  execute on function wfo.fn_save_my_certification(uuid, jsonb)            to authenticated, postgres;
grant  execute on function wfo.fn_provision_employee(jsonb)                     to authenticated, postgres;
grant  execute on function wfo.fn_my_profile_summary()                          to authenticated, postgres;

do $$
declare v_fn text; v_role text;
begin
  foreach v_fn in array array['admin.fn_role_within_caller_authority(bigint,bigint)', 'wfo.fn_write_employee_profile(bigint,uuid,jsonb)'] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn::regprocedure, 'EXECUTE') then
        raise exception 'Post-condition failed: role % can EXECUTE the internal helper %.', v_role, v_fn;
      end if;
    end loop;
  end loop;
  foreach v_fn in array array[
    'admin.fn_set_role_org_assignable(bigint,boolean)', 'wfo.fn_assignable_roles()', 'wfo.fn_employee_by_request(uuid)', 'wfo.fn_employee_foundation_ready()', 'wfo.fn_employee_access(uuid)',
    'wfo.fn_grant_employee_role(uuid,bigint,bigint)', 'wfo.fn_revoke_employee_role(uuid,bigint)', 'wfo.fn_my_profile()', 'wfo.fn_update_my_profile(jsonb)',
    'wfo.fn_save_my_skill(uuid,integer)', 'wfo.fn_save_my_certification(uuid,jsonb)', 'wfo.fn_provision_employee(jsonb)', 'wfo.fn_my_profile_summary()'
  ] loop
    if has_function_privilege('anon', v_fn::regprocedure, 'EXECUTE') or has_function_privilege('service_role', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: anon or service_role can EXECUTE %.', v_fn;
    end if;
    if not has_function_privilege('authenticated', v_fn::regprocedure, 'EXECUTE') then
      raise exception 'Post-condition failed: authenticated cannot EXECUTE %.', v_fn;
    end if;
  end loop;
  if not exists (select 1 from information_schema.columns where table_schema = 'admin' and table_name = 'role' and column_name = 'org_assignable')
     or not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'creation_request_id') then
    raise exception 'Post-condition failed: a column was not created.';
  end if;
  if position('fn_write_employee_profile' in (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure)) = 0
     or position('org_assignable' in (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure)) = 0
     or position('fn_role_within_caller_authority' in (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure)) = 0
     or position('''existing''' in (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure)) > 0
     or position('app_user_id = v_profile' in (select prosrc from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure)) > 0 then
    raise exception 'Post-condition failed: wfo.fn_provision_employee was not rebuilt.';
  end if;
  if position('access_preview jsonb' in pg_get_function_result('wfo.fn_assignable_roles()'::regprocedure)) = 0 then
    raise exception 'Post-condition failed: wfo.fn_assignable_roles does not return the authoritative access preview.';
  end if;
  if position('fn_can_reset_user_credentials' in (select prosrc from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure)) = 0 then
    raise exception 'Post-condition failed: an existing-employee grant does not enforce strict privilege dominance.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';

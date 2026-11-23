-- Work Location becomes a REFERENCE to an organization-owned location record.
--
-- DEPENDS ON 20260930250000_onboarding_and_employee_provisioning.sql (it replaces one function that migration
-- introduces). NOT APPLIED to any database. Do not apply until Backend Phase 1 has been rehearsed on a scratch
-- copy; this file is part of that rehearsal, after 250000.
--
-- ============================================================================================
-- WHY THIS EXISTS (verified read-only against live DruthionOne, 2026-09-25)
-- ============================================================================================
--   * wfo.wfo_employee has only `work_location text` -- free text. The approved model is
--       organization -> organization_location -> wfo_employee.work_location_id (optional)
--     and no Legal Entity is needed to SELECT a location.
--   * admin.organization_location exists and is organization-scoped, but its SELECT policy
--     (20260930180000) is `fn_has_interface_privilege_in_org(organization_id, {'MFIN_ADM_LOCATION'}, 'READ')`.
--     A Workforce HR user holds no MFIN grant, so the Employee form could not list a single location.
--   * organization_location.legal_entity_id is NOT NULL: locations are CREATED by the MFIN master-data screen.
--     This migration does not create, edit or delete locations, and does not touch that table's policies.
--
-- ============================================================================================
-- WHAT THIS FILE DOES
-- ============================================================================================
--   1. wfo.wfo_employee.work_location_id uuid NULL -> admin.organization_location(id) ON DELETE RESTRICT.
--      Organization deletion removes employees before locations (20260930210000 section 7), so RESTRICT is safe.
--      The free-text `work_location` column STAYS, as READ-ONLY historical display data for rows that predate this:
--      it can be cleared but never set or changed again (item 2), and no create/edit/onboarding path writes it.
--   2. A BEFORE INSERT/UPDATE trigger: the location must belong to the EMPLOYEE'S organization and be ACTIVE. This is
--      the same guarantee wfo.fn_wfo_employee_validate_linkage gives department/job/manager, on every write path.
--      SECURITY DEFINER, because the caller cannot read organization_location under its own policy. The same trigger
--      RETIRES THE LEGACY TEXT for every writer, service_role and the older wfo.fn_hire_employee included: an insert
--      carrying a non-blank `work_location`, or an update that sets it to a different non-null value, is refused (23514).
--      Clearing it (to NULL) stays possible, so historical text can be retired later.
--   3. wfo.fn_work_locations(): the ONLY read path Workforce gets. Caller's ACTIVE organization only (derived
--      server-side, never a parameter), requires WFO_HR_EMPLOYEE READ, and returns identifiers, names, type and
--      geography ids -- NOT the street address. Every status is returned so an employee whose location was later
--      deactivated still shows its name; the picker filters to ACTIVE.
--   4. wfo.fn_create_employee_record: recreated with two changes. It writes work_location_id from
--      p_employee ->> 'work_location_id', and it no longer writes `work_location` at all -- a payload that still carries
--      a non-blank `work_location` is REFUSED (23514) rather than silently dropped, so a stale client cannot believe a
--      location was recorded. Both provisioning workflows (fn_provision_employee and
--      admin.fn_complete_organization_setup) pass their employee object straight through, so both follow this.
--      A NEW ORGANIZATION'S FIRST ADMINISTRATOR is therefore created with no location: the organization owns none yet.
--
-- Nothing here reads or writes admin.app_user.user_id.

alter table wfo.wfo_employee
  add column if not exists work_location_id uuid references admin.organization_location (id) on delete restrict;

create index if not exists ix_wfo_employee_work_location on wfo.wfo_employee (work_location_id) where work_location_id is not null;

create or replace function wfo.fn_wfo_employee_validate_work_location()
returns trigger
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org    bigint;
  v_status text;
begin
  -- The legacy free text is retired: read-only historical data. Clearing is allowed; setting or changing is not.
  if (tg_op = 'INSERT' and nullif(btrim(coalesce(new.work_location, '')), '') is not null)
     or (tg_op = 'UPDATE' and new.work_location is not null and new.work_location is distinct from old.work_location) then
    raise exception 'Work location text is retired: assign a work location record (work_location_id) instead.'
      using errcode = '23514';
  end if;

  if new.work_location_id is not null
     and (tg_op = 'INSERT'
          or new.work_location_id is distinct from old.work_location_id
          or new.organization_id is distinct from old.organization_id) then
    select l.organization_id, l.status into v_org, v_status
    from admin.organization_location l where l.id = new.work_location_id;
    if v_org is null or v_org is distinct from new.organization_id then
      raise exception 'Work location % does not belong to organization %.', new.work_location_id, new.organization_id
        using errcode = '23514';
    end if;
    if v_status is distinct from 'ACTIVE' then
      raise exception 'Work location % is inactive and cannot receive new assignments.', new.work_location_id
        using errcode = '23514';
    end if;
  end if;
  return new;
end;
$function$;

drop trigger if exists wfo_employee_validate_work_location on wfo.wfo_employee;
create trigger wfo_employee_validate_work_location
  before insert or update of work_location_id, work_location, organization_id on wfo.wfo_employee
  for each row execute function wfo.fn_wfo_employee_validate_work_location();

create or replace function wfo.fn_work_locations()
returns table (location_id uuid, location_code text, location_name text, location_type text, city_id bigint, state_id bigint, country_id bigint, status text)
language plpgsql
stable
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
begin
  if v_org is null or auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active organization for the current session.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_HR_EMPLOYEE']::text[], 'READ') then
    raise exception 'You are not authorized to read work locations in this organization.' using errcode = '42501';
  end if;
  return query
  select l.id, l.location_code::text, l.location_name::text, l.location_type::text, l.city_id, l.state_id, l.country_id, l.status::text
  from admin.organization_location l
  where l.organization_id = v_org
  order by l.location_name;
end;
$function$;

-- fn_create_employee_record: identical to 20260930250000 except (a) `work_location` is no longer written and a non-blank
-- `work_location` in the payload is refused, and (b) `work_location_id` is written.
create or replace function wfo.fn_create_employee_record(
  p_organization_id bigint,
  p_auth_user_id uuid,
  p_app_user_id bigint,
  p_employee jsonb
)
returns uuid
language plpgsql
security definer
set search_path to 'wfo', 'admin', 'pg_temp'
as $function$
declare
  v_id     uuid;
  v_state  text;
  v_type   text := coalesce(nullif(btrim(p_employee ->> 'employment_type'), ''), 'employee');
  v_status text := coalesce(nullif(btrim(p_employee ->> 'employment_status'), ''), 'active');
begin
  if p_organization_id is null or p_employee is null then
    raise exception 'An organization and employee details are required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'first_name'), '') = '' or coalesce(btrim(p_employee ->> 'last_name'), '') = '' then
    raise exception 'First name and last name are required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'work_email'), '') = '' then
    raise exception 'Work email is required.' using errcode = '23514';
  end if;
  if coalesce(btrim(p_employee ->> 'hire_date'), '') = '' then
    raise exception 'Hire date is required.' using errcode = '23514';
  end if;
  if nullif(btrim(coalesce(p_employee ->> 'work_location', '')), '') is not null then
    raise exception 'Work location text is retired: assign a work location record (work_location_id) instead.' using errcode = '23514';
  end if;
  if v_type not in ('employee', 'contractor', 'intern') then
    raise exception 'Unsupported employee type.' using errcode = '23514';
  end if;
  if v_status not in ('prospective', 'active', 'on_leave', 'on_notice', 'suspended') then
    raise exception 'Unsupported employment status for a new employee.' using errcode = '23514';
  end if;

  if p_auth_user_id is not null then
    select e.employee_id, e.employment_status into v_id, v_state
    from wfo.wfo_employee e
    where e.organization_id = p_organization_id and e.auth_user_id = p_auth_user_id
    order by (e.employment_status = 'terminated'), e.created_at desc
    limit 1;
    if v_id is not null then
      if v_state = 'terminated' then
        raise exception 'A terminated employee record already exists for this login in this organization.' using errcode = '23505';
      end if;
      return v_id;
    end if;
  end if;

  insert into wfo.wfo_employee (
    organization_id, app_user_id, auth_user_id, first_name, middle_name, last_name, preferred_name,
    work_email, work_phone, title, department_id, job_id, manager_employee_id,
    employment_type, employment_status, hire_date, work_location_id
  ) values (
    p_organization_id, p_app_user_id, p_auth_user_id,
    btrim(p_employee ->> 'first_name'), nullif(btrim(coalesce(p_employee ->> 'middle_name', '')), ''),
    btrim(p_employee ->> 'last_name'), nullif(btrim(coalesce(p_employee ->> 'preferred_name', '')), ''),
    btrim(p_employee ->> 'work_email'), nullif(btrim(coalesce(p_employee ->> 'work_phone', '')), ''),
    nullif(btrim(coalesce(p_employee ->> 'title', '')), ''),
    nullif(p_employee ->> 'department_id', '')::uuid, nullif(p_employee ->> 'job_id', '')::uuid,
    nullif(p_employee ->> 'manager_employee_id', '')::uuid,
    v_type, v_status, (p_employee ->> 'hire_date')::date,
    nullif(btrim(coalesce(p_employee ->> 'work_location_id', '')), '')::uuid
  ) returning employee_id into v_id;

  return v_id;
end;
$function$;

revoke all on function wfo.fn_wfo_employee_validate_work_location()      from public, anon, authenticated, service_role;
revoke all on function wfo.fn_work_locations()                          from public, anon, authenticated, service_role;
revoke all on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) from public, anon, authenticated, service_role;
grant  execute on function wfo.fn_wfo_employee_validate_work_location() to postgres;
grant  execute on function wfo.fn_work_locations()                      to authenticated, postgres;
grant  execute on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) to postgres;

do $$
declare
  v_fn text;
  v_role text;
begin
  foreach v_fn in array array['wfo.fn_wfo_employee_validate_work_location()', 'wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)'] loop
    foreach v_role in array array['anon', 'authenticated', 'service_role'] loop
      if has_function_privilege(v_role, v_fn::regprocedure, 'EXECUTE') then
        raise exception 'Post-condition failed: role % can EXECUTE the internal helper %.', v_role, v_fn;
      end if;
    end loop;
  end loop;

  if has_function_privilege('anon', 'wfo.fn_work_locations()'::regprocedure, 'EXECUTE')
     or has_function_privilege('service_role', 'wfo.fn_work_locations()'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: anon or service_role can EXECUTE wfo.fn_work_locations().';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_work_locations()'::regprocedure, 'EXECUTE') then
    raise exception 'Post-condition failed: authenticated cannot EXECUTE wfo.fn_work_locations().';
  end if;
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee' and column_name = 'work_location_id') then
    raise exception 'Post-condition failed: wfo.wfo_employee.work_location_id was not created.';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'wfo_employee_validate_work_location' and tgrelid = 'wfo.wfo_employee'::regclass and not tgisinternal) then
    raise exception 'Post-condition failed: the work-location integrity trigger is missing.';
  end if;
end $$;

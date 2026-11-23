-- Rollback for 20260930260000_wfo_work_location_reference.sql.
--
-- WHAT THIS REVERSES: everything that migration introduces --
--   * restores wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) to its 20260930250000 body (md5-guarded);
--   * drops the integrity trigger and its function, wfo.fn_work_locations(), the index, and the column
--     wfo.wfo_employee.work_location_id.
--
-- IRREVERSIBLE / NOT REVERSED -- read before relying on this file:
--   L1. DROPPING THE COLUMN DISCARDS EVERY work_location_id THAT WAS SET while the migration was applied. The legacy
--       free-text `work_location` is untouched and is what those employees fall back to. Back the column up first
--       if the assignments matter:  create table wfo._bak_work_location as
--       select employee_id, work_location_id from wfo.wfo_employee where work_location_id is not null;
--   L2. ORDER WITH THE FRONTEND. The Employee form calls wfo.fn_work_locations() and sends work_location_id. Ship the
--       previous frontend FIRST, or the location picker errors and an employee create carrying work_location_id is
--       silently created without a location (the restored function ignores the key).
--
-- Safe to run when the migration was never applied: the guard accepts either body, every DROP is IF EXISTS.

begin;

do $$
declare
  v_cur text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_cur from pg_proc p where p.oid = to_regprocedure('wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb)');
  if v_cur is null then
    raise exception 'Rollback guard: wfo.fn_create_employee_record(bigint,uuid,bigint,jsonb) does not exist.';
  end if;
  if v_cur <> 'c3f161bb51ddea3a33e1de88ae08bd7d' and v_cur <> 'a1ca0b952f1d563d2069915aff1ef16d' then
    raise exception 'Rollback guard: wfo.fn_create_employee_record has been changed since 20260930260000 (current md5 %). Restoring the 20260930250000 body would overwrite that change.', v_cur;
  end if;
end $$;

-- The 20260930250000 body, verbatim.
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
    employment_type, employment_status, hire_date, work_location
  ) values (
    p_organization_id, p_app_user_id, p_auth_user_id,
    btrim(p_employee ->> 'first_name'), nullif(btrim(coalesce(p_employee ->> 'middle_name', '')), ''),
    btrim(p_employee ->> 'last_name'), nullif(btrim(coalesce(p_employee ->> 'preferred_name', '')), ''),
    btrim(p_employee ->> 'work_email'), nullif(btrim(coalesce(p_employee ->> 'work_phone', '')), ''),
    nullif(btrim(coalesce(p_employee ->> 'title', '')), ''),
    nullif(p_employee ->> 'department_id', '')::uuid, nullif(p_employee ->> 'job_id', '')::uuid,
    nullif(p_employee ->> 'manager_employee_id', '')::uuid,
    v_type, v_status, (p_employee ->> 'hire_date')::date,
    nullif(btrim(coalesce(p_employee ->> 'work_location', '')), '')
  ) returning employee_id into v_id;

  return v_id;
end;
$function$;

revoke all on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) from public, anon, authenticated, service_role;
grant  execute on function wfo.fn_create_employee_record(bigint, uuid, bigint, jsonb) to postgres;

drop trigger  if exists wfo_employee_validate_work_location on wfo.wfo_employee;
drop function if exists wfo.fn_wfo_employee_validate_work_location();
drop function if exists wfo.fn_work_locations();
drop index    if exists wfo.ix_wfo_employee_work_location;
alter table wfo.wfo_employee drop column if exists work_location_id;

commit;

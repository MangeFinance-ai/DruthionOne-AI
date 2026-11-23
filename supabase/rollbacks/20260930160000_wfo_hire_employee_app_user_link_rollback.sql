-- Rollback for 20260930160000_wfo_hire_employee_app_user_link.sql
begin;

update admin.application_interface set component_key = 'wfo.resources' where interface_code = 'WFO_HR_EMPLOYEE';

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

commit;

notify pgrst, 'reload schema';

-- NOT RUN: requires proposed migration 20261022100000 and a disposable Supabase database.
-- Run while authenticated as an employee who has at least one published payslip.
-- These behavior assertions intentionally use the caller JWT and do not accept employee/org ids.
begin;

do $test$
declare
  v_uid uuid := auth.uid();
  v_org bigint := admin.fn_caller_organization_id();
  v_employee uuid;
  v_slips jsonb;
  v_slip jsonb;
  v_detail jsonb;
begin
  if current_user <> 'authenticated' then
    raise exception 'TEST_SETUP: execute as authenticated with an employee JWT';
  end if;
  if v_uid is null or v_org is null then
    raise exception 'TEST_SETUP: auth.uid() and active organization are required';
  end if;
  select e.employee_id into v_employee from wfo.wfo_employee e
  where e.auth_user_id = v_uid and e.organization_id = v_org
    and e.employment_status in ('active','on_leave','on_notice');
  if v_employee is null then raise exception 'TEST_SETUP: active employee fixture required'; end if;

  v_slips := wfo.fn_my_payslips();
  if jsonb_typeof(v_slips) <> 'array' then raise exception 'ASSERT: list must return a JSON array'; end if;
  if exists (select 1 from jsonb_array_elements(v_slips) s
      where s ->> 'employee_id' is distinct from v_employee::text
         or s ->> 'organization_id' is distinct from v_org::text
         or s ->> 'status' is distinct from 'published') then
    raise exception 'ASSERT: list returned another employee, organization, or unpublished row';
  end if;
  v_slip := v_slips -> 0;
  if v_slip is not null then
    v_detail := wfo.fn_my_payslip_detail((v_slip ->> 'payslip_id')::uuid);
    if v_detail -> 'payslip' ->> 'employee_id' is distinct from v_employee::text
       or jsonb_typeof(v_detail -> 'earnings') <> 'array'
       or jsonb_typeof(v_detail -> 'deductions') <> 'array' then
      raise exception 'ASSERT: detail must be self-scoped and return earning/deduction arrays';
    end if;
  end if;
end
$test$;

rollback;

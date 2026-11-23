-- NOT RUN: requires a disposable Supabase database. Run after applying the proposed guarded dashboard
-- migration (20261022110000), which also aligns aggregate filters with the live uppercase L2 ledger codes.
-- Run as authenticated employee in an organization containing exactly two active leave types,
-- current-year ledger entries for both types, at least one pending request, and request history.
-- The fixture employee must have WFO_MY_LEAVE:READ in the active organization.
begin;

do $test$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_emp uuid := wfo.fn_current_employee_id();
  v_year integer := extract(year from current_date)::integer;
  v_result jsonb;
  v_balance jsonb;
  v_type_count integer;
  v_accrued numeric;
  v_used numeric;
  v_balance_expected numeric;
  v_pending numeric;
begin
  if current_user <> 'authenticated' then
    raise exception 'TEST_SETUP: execute as authenticated with an employee JWT';
  end if;
  if v_org is null or v_emp is null then
    raise exception 'TEST_SETUP: active organization and employee are required';
  end if;
  if (select count(*) from wfo.wfo_leave_type
      where organization_id = v_org and is_active) <> 2 then
    raise exception 'TEST_SETUP: employee organization must have exactly two active leave types';
  end if;
  select count(distinct leave_type_id) into v_type_count
  from wfo.wfo_leave_ledger
  where organization_id = v_org and employee_id = v_emp and leave_year = v_year;
  if v_type_count <> 2 then
    raise exception 'TEST_SETUP: employee must have current-year ledger entries for both active leave types';
  end if;
  if not exists (select 1 from wfo.wfo_leave_request
      where organization_id = v_org and employee_id = v_emp and leave_year = v_year and status = 'pending') then
    raise exception 'TEST_SETUP: employee must have a pending leave request';
  end if;
  if not exists (select 1 from wfo.wfo_leave_request_history
      where organization_id = v_org and employee_id = v_emp) then
    raise exception 'TEST_SETUP: employee must have leave request history';
  end if;

  v_result := wfo.fn_my_leave_dashboard();
  if jsonb_typeof(v_result -> 'balances') <> 'array'
     or jsonb_array_length(v_result -> 'balances') <> 2 then
    raise exception 'ASSERT: dashboard must return one balance row for each of the two active types';
  end if;
  if jsonb_typeof(v_result -> 'history') <> 'array'
     or jsonb_array_length(v_result -> 'history') < 1 then
    raise exception 'ASSERT: dashboard must return employee request history';
  end if;
  if exists (select 1 from jsonb_array_elements(v_result -> 'history') h
      where not exists (select 1 from wfo.wfo_leave_request lr
        where lr.leave_request_id = (h ->> 'leave_request_id')::uuid
          and lr.organization_id = v_org and lr.employee_id = v_emp)) then
    raise exception 'ASSERT: request history contains another employee or organization';
  end if;

  for v_balance in select value from jsonb_array_elements(v_result -> 'balances') loop
  select coalesce(sum(ll.amount) filter (where ll.entry_type in ('ENTITLEMENT','OPENING','ADJUSTMENT','CARRY_FORWARD')), 0),
           -coalesce(sum(ll.amount) filter (where ll.entry_type = 'USAGE'), 0),
           coalesce(sum(ll.amount), 0)
      into v_accrued, v_used, v_balance_expected
    from wfo.wfo_leave_ledger ll
    where ll.organization_id = v_org and ll.employee_id = v_emp
      and ll.leave_type_id = (v_balance ->> 'leave_type_id')::uuid and ll.leave_year = v_year;
    select coalesce(sum(lr.days), 0) into v_pending
    from wfo.wfo_leave_request lr
    where lr.organization_id = v_org and lr.employee_id = v_emp
      and lr.leave_type_id = (v_balance ->> 'leave_type_id')::uuid
      and lr.leave_year = v_year and lr.status = 'pending';
    if (v_balance ->> 'accrued')::numeric <> v_accrued
       or (v_balance ->> 'used')::numeric <> v_used
       or (v_balance ->> 'balance')::numeric <> v_balance_expected
       or (v_balance ->> 'pending_days')::numeric <> v_pending then
      raise exception 'ASSERT: wrong aggregates for leave type %', v_balance ->> 'leave_type_id';
    end if;
  end loop;
end
$test$;

rollback;

-- PROPOSED ONLY — do not apply until the payroll policy discovery is reconciled.
-- New self-scoped employee read functions; no existing function is replaced.
-- Rollback: supabase/ats-adoption/rollbacks/20261022100000_wfo_my_payslips_rpc_PROPOSED_rollback.sql

begin;

do $preflight$
declare
  v_missing text[] := array[]::text[];
  v_missing_columns text[];
begin
  if to_regclass('wfo.wfo_payslip') is null then v_missing := array_append(v_missing, 'wfo.wfo_payslip'); end if;
  if to_regclass('wfo.wfo_payslip_earning') is null then v_missing := array_append(v_missing, 'wfo.wfo_payslip_earning'); end if;
  if to_regclass('wfo.wfo_payslip_deduction') is null then v_missing := array_append(v_missing, 'wfo.wfo_payslip_deduction'); end if;
  if to_regclass('wfo.wfo_employee') is null then v_missing := array_append(v_missing, 'wfo.wfo_employee'); end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null then v_missing := array_append(v_missing, 'admin.fn_caller_organization_id()'); end if;
  if to_regprocedure('admin.fn_session_must_change_password()') is null then v_missing := array_append(v_missing, 'admin.fn_session_must_change_password()'); end if;
  if to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null then v_missing := array_append(v_missing, 'admin.fn_has_interface_privilege_in_org(bigint,text[],text)'); end if;
  if to_regprocedure('wfo.fn_my_payslips()') is not null then v_missing := array_append(v_missing, 'unexpected existing signature wfo.fn_my_payslips()'); end if;
  if to_regprocedure('wfo.fn_my_payslip_detail(uuid)') is not null then v_missing := array_append(v_missing, 'unexpected existing signature wfo.fn_my_payslip_detail(uuid)'); end if;

  select array_agg(format('%I.%I missing', expected.table_name, expected.column_name) order by expected.table_name, expected.column_name)
  into v_missing_columns
  from (values
      ('wfo_payslip','payslip_id'), ('wfo_payslip','organization_id'), ('wfo_payslip','employee_id'),
      ('wfo_payslip','run_id'), ('wfo_payslip','legal_entity_id'), ('wfo_payslip','period_start'),
      ('wfo_payslip','period_end'), ('wfo_payslip','currency_code'), ('wfo_payslip','gross_pay'),
      ('wfo_payslip','total_deductions'), ('wfo_payslip','net_pay'), ('wfo_payslip','status'),
      ('wfo_payslip','approved_by_auth_user_id'), ('wfo_payslip','approved_at'),
      ('wfo_payslip','published_at'), ('wfo_payslip','published_by_auth_user_id'),
      ('wfo_payslip_earning','payslip_id'), ('wfo_payslip_earning','organization_id'),
      ('wfo_payslip_earning','component_label'), ('wfo_payslip_earning','description'),
      ('wfo_payslip_earning','amount'), ('wfo_payslip_earning','display_order'),
      ('wfo_payslip_deduction','payslip_id'), ('wfo_payslip_deduction','organization_id'),
      ('wfo_payslip_deduction','component_label'), ('wfo_payslip_deduction','description'),
      ('wfo_payslip_deduction','amount'), ('wfo_payslip_deduction','display_order'),
      ('wfo_payslip_deduction','show_on_payslip'),
      ('wfo_employee','employee_id'), ('wfo_employee','organization_id'),
      ('wfo_employee','auth_user_id'), ('wfo_employee','employment_status')
  ) expected(table_name, column_name)
  where not exists (
      select 1 from information_schema.columns c
      where c.table_schema = 'wfo' and c.table_name = expected.table_name and c.column_name = expected.column_name
  );
  v_missing := v_missing || coalesce(v_missing_columns, array[]::text[]);

  if cardinality(v_missing) > 0 then
    raise exception 'WFO_MY_PAYSLIPS_RPC_SCHEMA_DRIFT: %', array_to_string(v_missing, ', ');
  end if;
end
$preflight$;

create function wfo.fn_my_payslips()
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, wfo, admin, auth, pg_temp
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_result jsonb;
begin
  if auth.uid() is null or v_org is null then
    raise exception 'An authenticated employee and active organization are required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before reading payslips.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PAYSLIPS']::text[], 'READ') then
    raise exception 'My Payslips access is required.' using errcode = '42501';
  end if;
  select e.employee_id into v_employee_id
  from wfo.wfo_employee e
  where e.auth_user_id = auth.uid() and e.organization_id = v_org
    and e.employment_status in ('active', 'on_leave', 'on_notice');
  if v_employee_id is null then
    raise exception 'An active employee record is required.' using errcode = '42501';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'payslip_id', p.payslip_id, 'organization_id', p.organization_id, 'employee_id', p.employee_id,
    'run_id', p.run_id, 'legal_entity_id', p.legal_entity_id, 'period_start', p.period_start,
    'period_end', p.period_end, 'currency_code', p.currency_code, 'gross_pay', p.gross_pay,
    'total_deductions', p.total_deductions, 'net_pay', p.net_pay, 'status', p.status,
    'approved_by_auth_user_id', p.approved_by_auth_user_id, 'approved_at', p.approved_at,
    'published_at', p.published_at, 'published_by_auth_user_id', p.published_by_auth_user_id
  ) order by p.period_end desc), '[]'::jsonb)
  into v_result
  from wfo.wfo_payslip p
  where p.organization_id = v_org and p.employee_id = v_employee_id and p.status = 'published';

  return v_result;
end;
$function$;

create function wfo.fn_my_payslip_detail(p_payslip_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = pg_catalog, wfo, admin, auth, pg_temp
as $function$
declare
  v_org bigint := admin.fn_caller_organization_id();
  v_employee_id uuid;
  v_slip jsonb;
  v_earnings jsonb;
  v_deductions jsonb;
begin
  if auth.uid() is null or v_org is null then
    raise exception 'An authenticated employee and active organization are required.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before reading payslips.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_PAYSLIPS']::text[], 'READ') then
    raise exception 'My Payslips access is required.' using errcode = '42501';
  end if;
  select e.employee_id into v_employee_id
  from wfo.wfo_employee e
  where e.auth_user_id = auth.uid() and e.organization_id = v_org
    and e.employment_status in ('active', 'on_leave', 'on_notice');
  if v_employee_id is null then
    raise exception 'An active employee record is required.' using errcode = '42501';
  end if;

  select jsonb_build_object(
    'payslip_id', p.payslip_id, 'organization_id', p.organization_id, 'employee_id', p.employee_id,
    'run_id', p.run_id, 'legal_entity_id', p.legal_entity_id, 'period_start', p.period_start,
    'period_end', p.period_end, 'currency_code', p.currency_code, 'gross_pay', p.gross_pay,
    'total_deductions', p.total_deductions, 'net_pay', p.net_pay, 'status', p.status,
    'approved_by_auth_user_id', p.approved_by_auth_user_id, 'approved_at', p.approved_at,
    'published_at', p.published_at, 'published_by_auth_user_id', p.published_by_auth_user_id
  ) into v_slip
  from wfo.wfo_payslip p
  where p.payslip_id = p_payslip_id and p.organization_id = v_org
    and p.employee_id = v_employee_id and p.status = 'published';
  if v_slip is null then
    return null;
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
    'component_label', e.component_label, 'description', e.description, 'amount', e.amount
  ) order by e.display_order), '[]'::jsonb)
  into v_earnings
  from wfo.wfo_payslip_earning e
  where e.payslip_id = p_payslip_id and e.organization_id = v_org;

  select coalesce(jsonb_agg(jsonb_build_object(
    'component_label', d.component_label, 'description', d.description, 'amount', d.amount
  ) order by d.display_order), '[]'::jsonb)
  into v_deductions
  from wfo.wfo_payslip_deduction d
  where d.payslip_id = p_payslip_id and d.organization_id = v_org and d.show_on_payslip is true;

  return jsonb_build_object('payslip', v_slip, 'earnings', v_earnings, 'deductions', v_deductions);
end;
$function$;

revoke all on function wfo.fn_my_payslips() from public, anon;
revoke all on function wfo.fn_my_payslip_detail(uuid) from public, anon;
grant execute on function wfo.fn_my_payslips() to authenticated;
grant execute on function wfo.fn_my_payslip_detail(uuid) to authenticated;

-- Postcheck: fail the transaction if signatures or intended ACLs did not converge.
do $postcheck$
begin
  if to_regprocedure('wfo.fn_my_payslips()') is null or to_regprocedure('wfo.fn_my_payslip_detail(uuid)') is null then
    raise exception 'WFO_MY_PAYSLIPS_RPC_POSTCHECK_FAILED: expected RPC signature missing';
  end if;
  if has_function_privilege('anon', 'wfo.fn_my_payslips()', 'EXECUTE')
     or has_function_privilege('anon', 'wfo.fn_my_payslip_detail(uuid)', 'EXECUTE')
     then
    raise exception 'WFO_MY_PAYSLIPS_RPC_POSTCHECK_FAILED: PUBLIC/anon can execute';
  end if;
  if not has_function_privilege('authenticated', 'wfo.fn_my_payslips()', 'EXECUTE')
     or not has_function_privilege('authenticated', 'wfo.fn_my_payslip_detail(uuid)', 'EXECUTE') then
    raise exception 'WFO_MY_PAYSLIPS_RPC_POSTCHECK_FAILED: authenticated execute missing';
  end if;
end
$postcheck$;

notify pgrst, 'reload schema';
commit;

-- PROPOSED -- NOT APPLIED.
-- File 75: employer cost stored on payslips and runs, and shown by the read functions.
-- Ledger version 20261119075000 (name payroll_employer_cost). Apply AFTER file 74 (20261119074000).
-- Adds: wfo.wfo_payslip.employer_cost, total_cost; wfo.wfo_payroll_run.total_employer_cost, total_cost (numeric not null default 0; a metadata-only change).
-- Edits (same signatures, SECURITY DEFINER, search_path = wfo, pg_temp restated; md5 of prosrc before):
--   wfo.fn_payslip_recalc  da745a9c5614a8742ff5bb97ca8c8de6
--   wfo.fn_wfo_payroll_runs  96713b21d46c399171a7e17b2f1260d1
--   wfo.fn_wfo_payroll_run_detail  b6969a9a522835e1bd83f249cb95d565
--   wfo.fn_payroll_register  aaa4ff123437ade70c4c2fe592e307ab
--   wfo.fn_payroll_report_department_cost  baec91e489d59b4376950faf7e1a5696
-- Employer cost = the sum of the payslip's deduction lines where borne_by = 'employer'. It never reduces net pay. Total cost = gross pay + employer cost.
-- Costs that never appear on a payslip (a premium billed to the company) are not payroll and are not included.
-- Backfill: ONE update of the payslip headers and ONE of the run headers, from the existing lines. It writes no payslip line, so the line lock trigger is not involved.
--   Preflight refuses if any trigger other than the five known ones is on those two header tables (then the backfill would not be safe to assume).
-- Error codes: none raised at run time; the preflight raises P0001 PAY75_DRIFT.
-- Rollback: rollbacks/75_payroll_employer_cost_PROPOSED_rollback.sql (restores the five functions byte for byte, then drops the four columns; the values are derived and are rebuilt by file 75 again).
begin;
do $preflight$
declare v_bad text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261119075000') then
    raise exception 'PAY75_DRIFT: file 75 is already applied. Nothing was changed.';
  end if;
  if exists (select 1 from supabase_migrations.schema_migrations where version > '20261119075000') then
    raise exception 'PAY75_DRIFT: a newer migration is applied; re-baseline this file first. Nothing was changed.';
  end if;
  if not exists (select 1 from supabase_migrations.schema_migrations where version = '20261119074000') then
    raise exception 'PAY75_DRIFT: file 74 (payroll_run_legal_entity) is not applied. Apply it first. Nothing was changed.';
  end if;
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and (
       (table_name = 'wfo_payslip' and column_name in ('employer_cost', 'total_cost')) or
       (table_name = 'wfo_payroll_run' and column_name in ('total_employer_cost', 'total_cost')))) then
    raise exception 'PAY75_DRIFT: one of the new columns already exists. Nothing was changed.';
  end if;
  select string_agg(b.fn, ', ') into v_bad
  from (values ('fn_payslip_recalc','da745a9c5614a8742ff5bb97ca8c8de6'),('fn_wfo_payroll_runs','96713b21d46c399171a7e17b2f1260d1'),('fn_wfo_payroll_run_detail','b6969a9a522835e1bd83f249cb95d565'),('fn_payroll_register','aaa4ff123437ade70c4c2fe592e307ab'),('fn_payroll_report_department_cost','baec91e489d59b4376950faf7e1a5696')) as b(fn, expected)
  where (select count(*) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn) <> 1
     or (select md5(p.prosrc) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn) is distinct from b.expected;
  if v_bad is not null then
    raise exception 'PAY75_DRIFT: wfo.% has changed since the baseline (or is missing or overloaded). Re-read it and re-baseline this file. Nothing was changed.', v_bad;
  end if;
  select string_agg(c.relname || '.' || t.tgname, ', ') into v_bad
  from pg_trigger t join pg_class c on c.oid = t.tgrelid
  where not t.tgisinternal and c.relnamespace = 'wfo'::regnamespace
    and ((c.relname = 'wfo_payroll_run' and t.tgname not in ('trg_wfo_00_entity_in_org', 'trg_wfo_10_entity_currency', 'trg_wfo_20_run_entity_required'))
      or (c.relname = 'wfo_payslip' and t.tgname not in ('trg_wfo_00_entity_in_org', 'trg_wfo_10_entity_currency')));
  if v_bad is not null then
    raise exception 'PAY75_DRIFT: unexpected trigger(s) on the payslip or run header: %. The backfill is not safe to assume. Nothing was changed.', v_bad;
  end if;
end $preflight$;

alter table wfo.wfo_payslip     add column employer_cost numeric not null default 0,
                                add column total_cost    numeric not null default 0;
alter table wfo.wfo_payroll_run add column total_employer_cost numeric not null default 0,
                                add column total_cost          numeric not null default 0;

-- Backfill from the existing lines (header rows only).
update wfo.wfo_payslip p
set employer_cost = coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employer'), 0),
    total_cost = coalesce(p.gross_pay, 0) + coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employer'), 0);
update wfo.wfo_payroll_run r
set total_employer_cost = coalesce((select sum(p.employer_cost) from wfo.wfo_payslip p where p.run_id = r.run_id), 0),
    total_cost = coalesce((select sum(p.total_cost) from wfo.wfo_payslip p where p.run_id = r.run_id), 0);

CREATE OR REPLACE FUNCTION wfo.fn_payslip_recalc(p_payslip_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_run_id uuid;
  v_gross  numeric;
  v_basic  numeric;
  v_ded    numeric;
  v_emp    numeric;
begin
  select run_id into v_run_id from wfo.wfo_payslip where payslip_id = p_payslip_id;

  select coalesce(sum(amount), 0), coalesce(sum(amount) filter (where earning_type = 'basic'), 0)
    into v_gross, v_basic
  from wfo.wfo_payslip_earning where payslip_id = p_payslip_id;

  -- Lines whose source is 'manual' stay exactly as the user set them.
  update wfo.wfo_payslip_deduction d
  set base_amount = case d.calculation_method when 'percentage_of_gross' then v_gross else v_basic end,
      amount = round(case d.calculation_method when 'percentage_of_gross' then v_gross else v_basic end * d.percentage / 100, 2),
      updated_at = now()
  where d.payslip_id = p_payslip_id
    and d.source = 'auto'
    and d.calculation_method in ('percentage_of_gross', 'percentage_of_basic')
    and d.percentage is not null;

  select coalesce(sum(amount), 0) into v_ded
  from wfo.wfo_payslip_deduction where payslip_id = p_payslip_id and borne_by = 'employee';

  -- Employer cost: lines the employer bears. They never reduce net pay.
  select coalesce(sum(amount), 0) into v_emp
  from wfo.wfo_payslip_deduction where payslip_id = p_payslip_id and borne_by = 'employer';

  update wfo.wfo_payslip
  set gross_pay = v_gross, total_deductions = v_ded, net_pay = v_gross - v_ded,
      employer_cost = v_emp, total_cost = v_gross + v_emp
  where payslip_id = p_payslip_id;

  if v_run_id is not null then
    update wfo.wfo_payroll_run r
    set total_gross = s.g, total_deductions = s.d, total_net = s.n, employee_count = s.c,
        total_employer_cost = s.e, total_cost = s.t, updated_at = now()
    from (select coalesce(sum(gross_pay), 0) g, coalesce(sum(total_deductions), 0) d,
                 coalesce(sum(net_pay), 0) n, count(*)::integer c,
                 coalesce(sum(employer_cost), 0) e, coalesce(sum(total_cost), 0) t
          from wfo.wfo_payslip where run_id = v_run_id) s
    where r.run_id = v_run_id;
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_payroll_runs(p_organization_id bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Monthly Payroll.' using errcode = '42501';
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'run_id', r.run_id, 'organization_id', r.organization_id, 'payroll_month', r.payroll_month,
      'period_start', r.period_start, 'period_end', r.period_end, 'status', r.status, 'currency_code', r.currency_code,
      'total_gross', r.total_gross, 'total_deductions', r.total_deductions, 'total_net', r.total_net,
      'total_employer_cost', r.total_employer_cost, 'total_cost', r.total_cost,
      'employee_count', r.employee_count, 'notes', r.notes, 'run_by_auth_user_id', r.run_by_auth_user_id,
      'approved_by_auth_user_id', r.approved_by_auth_user_id, 'approved_at', r.approved_at,
      'published_at', r.published_at, 'published_by_auth_user_id', r.published_by_auth_user_id,
      'payslips_draft', (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'draft'),
      'payslips_approved', (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'approved'),
      'payslips_published', (select count(*) from wfo.wfo_payslip p where p.run_id = r.run_id and p.status = 'published'))
      order by r.payroll_month desc, r.created_at desc)
    from wfo.wfo_payroll_run r where r.organization_id = p_organization_id), '[]'::jsonb);
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_wfo_payroll_run_detail(p_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_status text;
  v_runby uuid;
begin
  select organization_id, status, run_by_auth_user_id into v_org, v_status, v_runby from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002'; end if;
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Monthly Payroll.' using errcode = '42501';
  end if;

  return jsonb_build_object(
    'run', (select jsonb_build_object(
        'run_id', r.run_id, 'organization_id', r.organization_id, 'payroll_month', r.payroll_month,
        'period_start', r.period_start, 'period_end', r.period_end, 'status', r.status, 'currency_code', r.currency_code,
        'total_gross', r.total_gross, 'total_deductions', r.total_deductions, 'total_net', r.total_net,
        'total_employer_cost', r.total_employer_cost, 'total_cost', r.total_cost,
        'employee_count', r.employee_count, 'notes', r.notes, 'run_by_auth_user_id', r.run_by_auth_user_id,
        'approved_by_auth_user_id', r.approved_by_auth_user_id, 'approved_at', r.approved_at,
        'published_at', r.published_at, 'published_by_auth_user_id', r.published_by_auth_user_id)
      from wfo.wfo_payroll_run r where r.run_id = p_run_id),
    'payslips', coalesce((
      select jsonb_agg(jsonb_build_object(
        'payslip_id', p.payslip_id, 'employee_id', p.employee_id,
        'employee_name', trim(e.first_name || ' ' || e.last_name), 'employee_number', e.employee_number,
        'period_start', p.period_start, 'period_end', p.period_end, 'currency_code', p.currency_code,
        'gross_pay', p.gross_pay, 'total_deductions', p.total_deductions, 'net_pay', p.net_pay,
        'employer_cost', p.employer_cost, 'total_cost', p.total_cost, 'status', p.status,
        'approved_at', p.approved_at, 'approved_by_auth_user_id', p.approved_by_auth_user_id,
        'published_at', p.published_at, 'published_by_auth_user_id', p.published_by_auth_user_id)
        order by e.employee_number)
      from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id
      where p.run_id = p_run_id), '[]'::jsonb));
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_payroll_register(p_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_rows jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select organization_id into v_org from wfo.wfo_payroll_run where run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_MONTHLY_PAYROLL'], 'EXPORT') then
    raise exception 'You do not have EXPORT permission on Monthly Payroll.' using errcode = '42501';
  end if;
  select jsonb_agg(jsonb_build_object(
      'employee_number', e.employee_number, 'employee_name', trim(e.first_name || ' ' || e.last_name),
      'period_start', p.period_start, 'period_end', p.period_end, 'currency', p.currency_code,
      'gross_pay', p.gross_pay,
      'tds', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.deduction_type = 'tds'), 0),
      'professional_tax', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.deduction_type = 'pt'), 0),
      'total_deductions', p.total_deductions, 'net_pay', p.net_pay,
      'employer_cost', p.employer_cost, 'total_cost', p.total_cost, 'status', p.status) order by e.employee_number)
  into v_rows
  from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id where p.run_id = p_run_id;
  if v_rows is null then
    raise exception 'That run has no payslips to export.' using errcode = '23514';
  end if;
  insert into wfo.wfo_payroll_download_log (organization_id, kind, run_id, actor_auth_user_id)
  values (v_org, 'register_csv', p_run_id, auth.uid());
  return v_rows;
end;
$function$;

CREATE OR REPLACE FUNCTION wfo.fn_payroll_report_department_cost(p_run_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'wfo', 'pg_temp'
AS $function$
declare
  v_org bigint;
  v_month date;
  v_status text;
  v_currency text;
  v_created timestamptz;
  v_depts jsonb;
  v_people jsonb;
  v_emp numeric;
  v_totcost numeric;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  select r.organization_id, coalesce(r.payroll_month, r.period_start), r.status, r.currency_code, r.created_at into v_org, v_month, v_status, v_currency, v_created
  from wfo.wfo_payroll_run r where r.run_id = p_run_id;
  if not found then
    raise exception 'Payroll run % does not exist.', p_run_id using errcode = 'P0002';
  end if;
  if v_org is distinct from admin.fn_caller_organization_id() then
    raise exception 'That run is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(v_org, array['MFIN_PAYROLL_REPORTS'], 'READ') then
    raise exception 'You do not have READ permission on Payroll reports.' using errcode = '42501';
  end if;
  with s as (
    select e.employee_number, coalesce(dep.department_name, 'No department') as department_name, dep.department_id, p.gross_pay, p.total_deductions, p.net_pay,
           coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d where d.payslip_id = p.payslip_id and d.borne_by = 'employer'), 0) as employer_cost
    from wfo.wfo_payslip p join wfo.wfo_employee e on e.employee_id = p.employee_id
    left join wfo.wfo_department dep on dep.department_id = e.department_id and dep.organization_id = v_org
    where p.run_id = p_run_id and p.organization_id = v_org
  )
  select
    (select coalesce(jsonb_agg(jsonb_build_object('department_id', x.department_id, 'department_name', x.department_name, 'employees', x.n, 'gross', x.gross, 'deductions', x.ded, 'net', x.net,
              'employer_cost', x.employer, 'total_cost', x.gross + x.employer, 'percent_of_gross', case when x.total_gross = 0 then 0 else round(x.gross / x.total_gross * 100, 1) end) order by x.gross desc, x.department_name), '[]'::jsonb)
     from (select t.department_id, t.department_name, count(*) as n, coalesce(sum(t.gross_pay), 0) as gross, coalesce(sum(t.total_deductions), 0) as ded, coalesce(sum(t.net_pay), 0) as net,
                  sum(t.employer_cost) as employer, sum(coalesce(sum(t.gross_pay), 0)) over () as total_gross
           from s t group by t.department_id, t.department_name) x),
    (select coalesce(jsonb_agg(jsonb_build_object('employee_number', t.employee_number, 'department_name', t.department_name) order by t.employee_number), '[]'::jsonb) from s t)
  into v_depts, v_people;
  select coalesce(sum((x ->> 'employer_cost')::numeric), 0), coalesce(sum((x ->> 'total_cost')::numeric), 0) into v_emp, v_totcost from jsonb_array_elements(v_depts) x;
  return jsonb_build_object('run_id', p_run_id, 'currency_code', v_currency, 'departments', v_depts, 'people', v_people,
                            'total_employer_cost', v_emp, 'total_cost', v_totcost);
end
$function$;

do $postcheck$
begin
  if (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_payslip_recalc','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail','fn_payroll_register','fn_payroll_report_department_cost') and prosecdef and proconfig @> array['search_path=wfo, pg_temp']) <> 5 then
    raise exception 'PAY75_POSTCHECK: a replaced function lost SECURITY DEFINER or its search_path. Rolling back.';
  end if;
  if exists (select 1 from wfo.wfo_payslip where total_cost is distinct from coalesce(gross_pay, 0) + employer_cost) then
    raise exception 'PAY75_POSTCHECK: a payslip total cost does not equal gross plus employer cost. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';
insert into supabase_migrations.schema_migrations (version, name) values ('20261119075000', 'payroll_employer_cost');
commit;

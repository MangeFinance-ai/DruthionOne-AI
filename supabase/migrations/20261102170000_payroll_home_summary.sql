-- PROPOSED -- NOT APPLIED. Payroll build, file 35: wfo.fn_payroll_home_summary, the numbers behind Payroll home (S3).
-- Records itself in supabase_migrations.schema_migrations as 20261102170000 (name payroll_home_summary). Apply BEFORE the app deploy (the screen reads it); file 40 adds the menu row afterwards.
--
-- WHAT IT RETURNS (jsonb, plain numbers, NO personal data: no employee id, name or number anywhere):
--   { organization_id, currency_code (admin.organization; the screen never defaults to a currency), this_month (first day of the current month),
--     run_state: null | { run_id, status, payroll_month }          the NON-CANCELLED run of the current month, at most one (a draft counts here: it is what "next payroll run" shows),
--     trend:  [ { run_id, payroll_month, status, gross, deductions, net, employee_count } ... ]   the last 12 APPROVED runs, oldest to newest,
--     latest: null | the newest trend element plus previous_net (net of the run before it, null when there is only one),
--     split:  null | { earnings:[{type, amount}], statutory:[{code, label, amount}], other_deductions:[{type, amount}], employer_cost }   the lines of the latest approved run }
--   APPROVED = status processing or processed. Drafts and cancelled runs NEVER count toward trend, latest or split.
--   statutory = wfo_payslip_deduction rows with is_statutory the EMPLOYEE bears; other_deductions = the employee-borne rest; employer_cost = every employer-borne line.
--   So gross = net + statutory + other_deductions for the latest run, which is what the ring on Payroll home draws.
--
-- GATE: READ on any of MFIN_PAYROLL_HOME, MFIN_PAYROLL_RUN, MFIN_MONTHLY_PAYROLL (any-of, exactly as file 31, so Pay runs and Run payroll holders can open the page before file 40 adds the Home row).
-- It needs no Workforce privilege. Errors: 28000 (no usable session or password change required), 42501 (another organization, or no MFIN privilege).

begin;

do $preflight$
declare v_missing text[] := '{}'; v_t text; v_c text;
begin
  if exists (select 1 from supabase_migrations.schema_migrations where version = '20261102170000') then
    raise exception 'PAYROLL_HOME_DRIFT: ledger row 20261102170000 already exists; this file is already applied. Nothing was changed.';
  end if;
  foreach v_t in array array['wfo.wfo_payroll_run', 'wfo.wfo_payslip', 'wfo.wfo_payslip_earning', 'wfo.wfo_payslip_deduction', 'admin.organization'] loop
    if to_regclass(v_t) is null then v_missing := array_append(v_missing, v_t); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_HOME_DRIFT: missing objects: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  foreach v_c in array array['earning_type', 'amount', 'payslip_id'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_payslip_earning' and column_name = v_c) then v_missing := array_append(v_missing, 'wfo_payslip_earning.' || v_c); end if;
  end loop;
  foreach v_c in array array['deduction_type', 'amount', 'payslip_id', 'is_statutory', 'statutory_code', 'borne_by', 'component_label'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_payslip_deduction' and column_name = v_c) then v_missing := array_append(v_missing, 'wfo_payslip_deduction.' || v_c); end if;
  end loop;
  foreach v_c in array array['status', 'payroll_month', 'period_start', 'total_gross', 'total_deductions', 'total_net', 'employee_count', 'created_at'] loop
    if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_payroll_run' and column_name = v_c) then v_missing := array_append(v_missing, 'wfo_payroll_run.' || v_c); end if;
  end loop;
  if cardinality(v_missing) > 0 then
    raise exception 'PAYROLL_HOME_DRIFT: missing columns: %. Nothing was changed.', array_to_string(v_missing, ', ');
  end if;
  if to_regprocedure('admin.fn_caller_organization_id()') is null or to_regprocedure('admin.fn_session_must_change_password()') is null
     or to_regprocedure('admin.fn_has_interface_privilege_in_org(bigint,text[],text)') is null or to_regprocedure('admin.fn_auth_user_is_active(uuid)') is null then
    raise exception 'PAYROLL_HOME_DRIFT: an admin helper is missing. Nothing was changed.';
  end if;
  if to_regprocedure('wfo.fn_payroll_home_summary(bigint)') is not null then
    raise exception 'PAYROLL_HOME_DRIFT: wfo.fn_payroll_home_summary already exists. Nothing was changed.';
  end if;
end $preflight$;

create function wfo.fn_payroll_home_summary(p_organization_id bigint) returns jsonb
language plpgsql stable security definer set search_path to 'wfo', 'pg_temp' as $f$
declare
  v_currency  text;
  v_this      date := date_trunc('month', current_date)::date;
  v_state     jsonb;
  v_trend     jsonb;
  v_n         integer;
  v_latest    jsonb;
  v_latest_id uuid;
  v_split     jsonb;
begin
  if auth.uid() is null or not admin.fn_auth_user_is_active(auth.uid()) then
    raise exception 'No active account was found for the current session.' using errcode = '28000';
  end if;
  if admin.fn_session_must_change_password() then
    raise exception 'Your session requires a password change before continuing.' using errcode = '28000';
  end if;
  if p_organization_id is null or p_organization_id is distinct from admin.fn_caller_organization_id() then
    raise exception 'That record is not in your active organization.' using errcode = '42501';
  end if;
  if not admin.fn_has_interface_privilege_in_org(p_organization_id, array['MFIN_PAYROLL_HOME', 'MFIN_PAYROLL_RUN', 'MFIN_MONTHLY_PAYROLL'], 'READ') then
    raise exception 'You do not have READ permission on Payroll.' using errcode = '42501';
  end if;

  select nullif(btrim(o.currency_code), '') into v_currency from admin.organization o where o.organization_id = p_organization_id;

  -- The current month's non-cancelled run (a draft is shown as "next payroll run"; it is never counted below).
  select jsonb_build_object('run_id', r.run_id, 'status', r.status, 'payroll_month', coalesce(r.payroll_month, r.period_start)) into v_state
  from wfo.wfo_payroll_run r
  where r.organization_id = p_organization_id and coalesce(r.payroll_month, r.period_start) = v_this and r.status <> 'cancelled'
  order by r.created_at desc limit 1;

  -- APPROVED runs only (processing or processed): the 12 newest, returned oldest to newest.
  select coalesce(jsonb_agg(jsonb_build_object(
           'run_id', t.run_id, 'payroll_month', t.m, 'status', t.status, 'gross', coalesce(t.total_gross, 0), 'deductions', coalesce(t.total_deductions, 0),
           'net', coalesce(t.total_net, 0), 'employee_count', coalesce(t.employee_count, 0)) order by t.m asc, t.created_at asc), '[]'::jsonb) into v_trend
  from (select r.run_id, r.status, r.total_gross, r.total_deductions, r.total_net, r.employee_count, r.created_at, coalesce(r.payroll_month, r.period_start) as m
        from wfo.wfo_payroll_run r
        where r.organization_id = p_organization_id and r.status in ('processing', 'processed')
        order by coalesce(r.payroll_month, r.period_start) desc, r.created_at desc limit 12) t;

  v_n := jsonb_array_length(v_trend);
  if v_n > 0 then
    v_latest    := (v_trend -> (v_n - 1)) || jsonb_build_object('previous_net', case when v_n >= 2 then (v_trend -> (v_n - 2)) -> 'net' else null end);
    v_latest_id := ((v_trend -> (v_n - 1)) ->> 'run_id')::uuid;

    select jsonb_build_object(
      'earnings', coalesce((select jsonb_agg(jsonb_build_object('type', x.k, 'amount', x.amt) order by x.amt desc, x.k)
                            from (select e.earning_type as k, sum(e.amount) as amt from wfo.wfo_payslip_earning e join wfo.wfo_payslip s on s.payslip_id = e.payslip_id
                                  where s.run_id = v_latest_id and s.organization_id = p_organization_id group by e.earning_type) x), '[]'::jsonb),
      'statutory', coalesce((select jsonb_agg(jsonb_build_object('code', x.k, 'label', x.lbl, 'amount', x.amt) order by x.amt desc, x.k)
                             from (select coalesce(d.statutory_code, d.deduction_type) as k, min(d.component_label) as lbl, sum(d.amount) as amt
                                   from wfo.wfo_payslip_deduction d join wfo.wfo_payslip s on s.payslip_id = d.payslip_id
                                   where s.run_id = v_latest_id and s.organization_id = p_organization_id and d.is_statutory and d.borne_by = 'employee'
                                   group by coalesce(d.statutory_code, d.deduction_type)) x), '[]'::jsonb),
      'other_deductions', coalesce((select jsonb_agg(jsonb_build_object('type', x.k, 'amount', x.amt) order by x.amt desc, x.k)
                                    from (select d.deduction_type as k, sum(d.amount) as amt
                                          from wfo.wfo_payslip_deduction d join wfo.wfo_payslip s on s.payslip_id = d.payslip_id
                                          where s.run_id = v_latest_id and s.organization_id = p_organization_id and not d.is_statutory and d.borne_by = 'employee'
                                          group by d.deduction_type) x), '[]'::jsonb),
      'employer_cost', coalesce((select sum(d.amount) from wfo.wfo_payslip_deduction d join wfo.wfo_payslip s on s.payslip_id = d.payslip_id
                                 where s.run_id = v_latest_id and s.organization_id = p_organization_id and d.borne_by = 'employer'), 0)
    ) into v_split;
  end if;

  return jsonb_build_object('organization_id', p_organization_id, 'currency_code', v_currency, 'this_month', v_this,
                            'run_state', v_state, 'trend', v_trend, 'latest', v_latest, 'split', v_split);
end
$f$;
revoke all on function wfo.fn_payroll_home_summary(bigint) from public, anon;
grant execute on function wfo.fn_payroll_home_summary(bigint) to authenticated;

do $postcheck$
declare v_def text;
begin
  if to_regprocedure('wfo.fn_payroll_home_summary(bigint)') is null then raise exception 'PAYROLL_HOME_DRIFT: postcheck failed, the function was not created. Rolling back.'; end if;
  if not (select prosecdef from pg_proc where oid = 'wfo.fn_payroll_home_summary(bigint)'::regprocedure)
     or has_function_privilege('anon', 'wfo.fn_payroll_home_summary(bigint)', 'execute') or has_function_privilege('public', 'wfo.fn_payroll_home_summary(bigint)', 'execute')
     or not has_function_privilege('authenticated', 'wfo.fn_payroll_home_summary(bigint)', 'execute') then
    raise exception 'PAYROLL_HOME_DRIFT: postcheck failed, security definer or execute grants are wrong. Rolling back.';
  end if;
  v_def := pg_get_functiondef('wfo.fn_payroll_home_summary(bigint)'::regprocedure);
  if position('wfo_employee' in v_def) > 0 or position('first_name' in v_def) > 0 or position('_enc' in v_def) > 0 then
    raise exception 'PAYROLL_HOME_DRIFT: postcheck failed, the function touches an employee or secret column. Rolling back.';
  end if;
end $postcheck$;

notify pgrst, 'reload schema';

insert into supabase_migrations.schema_migrations (version, name) values ('20261102170000', 'payroll_home_summary');

commit;

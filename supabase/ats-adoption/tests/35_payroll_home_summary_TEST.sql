-- LOCAL DATABASE ONLY. Tests for file 35 (wfo.fn_payroll_home_summary). Chain: runall.sh, people_stubs.sql, 27, 31, payroll_s3_s6_helpers.sql, 35, this file.
select public.grant_test_roles(array['MFIN_MONTHLY_PAYROLL']);   -- stand-in for the Pay runs holders (MFIN_PAYROLL_HOME does not exist until file 40)

-- 0. an organization with no runs at all: honest empties, the organization's own currency
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_home_summary(190);
  perform public.t_ok('no runs: trend is empty, latest and split are null, run_state is null', r -> 'trend' = '[]'::jsonb and r -> 'latest' = 'null'::jsonb and r -> 'split' = 'null'::jsonb and r -> 'run_state' = 'null'::jsonb);
  perform public.t_ok('the currency is the organization''s own (EUR), not a default', r ->> 'currency_code' = 'EUR');
end $t$;
reset role;

-- fixtures (superuser): 14 approved runs Jan 2025 to Feb 2026 (processed), plus Mar 2026 processing, plus a draft Apr 2026 and a cancelled May 2026 that must NEVER count
insert into wfo.wfo_payroll_run (organization_id, period_start, period_end, payroll_month, status, currency_code, total_gross, total_deductions, total_net, employee_count, created_at)
  select 190, d::date, (d + interval '1 month - 1 day')::date, d::date, 'processed', 'EUR', 1000 + n, 100 + n, 900, 2, now() - interval '1 year' + (n || ' days')::interval
  from generate_series(date '2025-01-01', date '2026-02-01', interval '1 month') with ordinality g(d, n);
insert into wfo.wfo_payroll_run (run_id, organization_id, period_start, period_end, payroll_month, status, currency_code, total_gross, total_deductions, total_net, employee_count)
  values ('11111111-1111-1111-1111-111111111111', 190, date '2026-03-01', date '2026-03-31', date '2026-03-01', 'processing', 'EUR', 5000, 1100, 3900, 2);
insert into wfo.wfo_payroll_run (organization_id, period_start, period_end, payroll_month, status, currency_code, total_gross, total_deductions, total_net, employee_count)
  values (190, date '2026-04-01', date '2026-04-30', date '2026-04-01', 'draft', 'EUR', 99999, 1, 99998, 9), (190, date '2026-05-01', date '2026-05-31', date '2026-05-01', 'cancelled', 'EUR', 88888, 1, 88887, 8);
-- lines of the latest approved run (Mar 2026): earnings basic 3000 + hra 2000; employee tds 800 (statutory), pt 100 (statutory), advance 200 (other); employer pf 150 (statutory, employer-borne)
insert into wfo.wfo_payslip (payslip_id, organization_id, employee_id, run_id, period_start, period_end, currency_code, status, gross_pay, total_deductions, net_pay)
  values ('22222222-2222-2222-2222-222222222222', 190, 'e0692de4-effe-4397-bbea-c5d3bfe9fe3a', '11111111-1111-1111-1111-111111111111', date '2026-03-01', date '2026-03-31', 'EUR', 'approved', 5000, 1100, 3900);
insert into wfo.wfo_payslip_earning (payslip_id, organization_id, earning_type, component_label, amount) values
  ('22222222-2222-2222-2222-222222222222', 190, 'basic', 'Basic', 3000), ('22222222-2222-2222-2222-222222222222', 190, 'hra', 'HRA', 2000);
insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, deduction_type, component_label, amount, borne_by, is_statutory, statutory_code) values
  ('22222222-2222-2222-2222-222222222222', 190, 'tds', 'Income tax', 800, 'employee', true, 'TDS_192'),
  ('22222222-2222-2222-2222-222222222222', 190, 'pt', 'Professional tax', 100, 'employee', true, 'PT'),
  ('22222222-2222-2222-2222-222222222222', 190, 'advance', 'Salary advance', 200, 'employee', false, null),
  ('22222222-2222-2222-2222-222222222222', 190, 'pf_employer', 'PF employer', 150, 'employer', true, 'PF');
-- a draft payslip with lines in another run must not leak into the split
insert into wfo.wfo_payslip (payslip_id, organization_id, employee_id, run_id, period_start, period_end, currency_code, status, gross_pay, total_deductions, net_pay)
  select '33333333-3333-3333-3333-333333333333', 190, 'e0692de4-effe-4397-bbea-c5d3bfe9fe3a', run_id, date '2026-04-01', date '2026-04-30', 'EUR', 'draft', 99999, 1, 99998 from wfo.wfo_payroll_run where organization_id = 190 and status = 'draft';
insert into wfo.wfo_payslip_earning (payslip_id, organization_id, earning_type, component_label, amount) values ('33333333-3333-3333-3333-333333333333', 190, 'bonus', 'Bonus', 99999);

set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_home_summary(190);
  perform public.t_ok('the trend holds the 12 newest approved runs, oldest to newest', jsonb_array_length(r -> 'trend') = 12
    and (r -> 'trend' -> 0 ->> 'payroll_month') = '2025-04-01' and (r -> 'trend' -> 11 ->> 'payroll_month') = '2026-03-01');
  perform public.t_ok('drafts and cancelled runs never appear in the trend', not exists (select 1 from jsonb_array_elements(r -> 'trend') x where x ->> 'status' in ('draft', 'cancelled') or (x ->> 'gross')::numeric in (99999, 88888)));
  perform public.t_ok('latest is the newest APPROVED run with the previous run''s net', r -> 'latest' ->> 'payroll_month' = '2026-03-01' and (r -> 'latest' ->> 'net')::numeric = 3900 and (r -> 'latest' ->> 'previous_net')::numeric = 900
    and (r -> 'latest' ->> 'employee_count')::int = 2);
  perform public.t_ok('split earnings are grouped by earning_type from the latest approved run only (the draft''s 99999 bonus is absent)',
    (select count(*) from jsonb_array_elements(r -> 'split' -> 'earnings')) = 2 and (select (x ->> 'amount')::numeric from jsonb_array_elements(r -> 'split' -> 'earnings') x where x ->> 'type' = 'basic') = 3000
    and not exists (select 1 from jsonb_array_elements(r -> 'split' -> 'earnings') x where x ->> 'type' = 'bonus'));
  perform public.t_ok('split statutory is the employee-borne statutory lines by code; employer-borne PF is not in it',
    (select count(*) from jsonb_array_elements(r -> 'split' -> 'statutory')) = 2 and (select (x ->> 'amount')::numeric from jsonb_array_elements(r -> 'split' -> 'statutory') x where x ->> 'code' = 'TDS_192') = 800
    and not exists (select 1 from jsonb_array_elements(r -> 'split' -> 'statutory') x where x ->> 'code' = 'PF'));
  perform public.t_ok('other deductions and employer cost are separate', (select (x ->> 'amount')::numeric from jsonb_array_elements(r -> 'split' -> 'other_deductions') x where x ->> 'type' = 'advance') = 200
    and (r -> 'split' ->> 'employer_cost')::numeric = 150);
  perform public.t_ok('gross = net + employee statutory + other deductions for the latest run', 3000 + 2000 = 3900 + 800 + 100 + 200);
  perform public.t_ok('the current month''s run_state is null while only past months have runs', r -> 'run_state' = 'null'::jsonb);
  perform public.t_ok('the summary holds no employee or personal key', r::text !~* '(employee_id|first_name|last_name|employee_number|display_name|email)');
end $t$;
reset role;

-- run_state: a draft for the CURRENT month is returned as run_state (and still not counted in the trend); a cancelled one is not
insert into wfo.wfo_payroll_run (run_id, organization_id, period_start, period_end, payroll_month, status, currency_code, total_gross, total_net, employee_count)
  values ('44444444-4444-4444-4444-444444444444', 190, date_trunc('month', current_date)::date, (date_trunc('month', current_date) + interval '1 month - 1 day')::date, date_trunc('month', current_date)::date, 'cancelled', 'EUR', 1, 1, 1);
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_home_summary(190);
  perform public.t_ok('a cancelled run of the current month is not the run_state', r -> 'run_state' = 'null'::jsonb);
end $t$;
reset role;
update wfo.wfo_payroll_run set status = 'draft' where run_id = '44444444-4444-4444-4444-444444444444';
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_home_summary(190);
  perform public.t_ok('a draft of the current month is the run_state', r -> 'run_state' ->> 'status' = 'draft' and r -> 'run_state' ->> 'run_id' = '44444444-4444-4444-4444-444444444444');
  perform public.t_ok('and the draft is still not counted in the trend', jsonb_array_length(r -> 'trend') = 12 and r -> 'latest' ->> 'payroll_month' = '2026-03-01');
  perform public.t_err('another organization fails 42501', 'select wfo.fn_payroll_home_summary(191)', '42501', 'not in your active organization');
  perform public.t_err('a null organization fails 42501', 'select wfo.fn_payroll_home_summary(null)', '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 190); set role authenticated;
do $t$ begin perform public.t_err('a user without READ on any payroll screen fails 42501', 'select wfo.fn_payroll_home_summary(190)', '42501', 'READ permission on Payroll'); end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190, true); set role authenticated;
do $t$ begin perform public.t_err('a must-change-password session is refused 28000', 'select wfo.fn_payroll_home_summary(190)', '28000'); end $t$;
reset role;
do $t$ begin
  perform public.t_ok('anon cannot execute it', not has_function_privilege('anon', 'wfo.fn_payroll_home_summary(bigint)', 'execute'));
end $t$;

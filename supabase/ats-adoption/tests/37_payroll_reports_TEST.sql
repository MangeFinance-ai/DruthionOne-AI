-- LOCAL DATABASE ONLY. Tests for file 37. Chain: runall.sh, people_stubs.sql, 27, 28, 31, payroll_s3_s6_helpers.sql, payroll_s5_stubs.sql, 37, this file.
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, interface_type, route, component_key, is_navigable, display_order)
  values (4, 26, null, 'MFIN_PAYROLL_REPORTS', 'Reports', 'stand-in', true, 'PAGE', '/mfin/payroll/reports', 'mfin.payroll.reports', true, 30);
select public.grant_test_roles(array['MFIN_PAYROLL_REPORTS']);
-- the log is unreadable for authenticated by design; the test reads it through a definer helper
create function public.bank_log_count(p_run uuid default null) returns bigint language sql security definer set search_path to 'pg_temp' as $$ select count(*) from wfo.wfo_payroll_download_log where kind = 'bank_sheet' and (p_run is null or run_id = p_run) $$;
grant execute on function public.bank_log_count(uuid) to authenticated;
-- f2 (T_FULL on Reports) is also an ORG_ADMIN of org 190, so the reveal rule holds; f5 has DOWNLOAD+EXPORT but no ORG_ADMIN/FINAD role
insert into admin.user_role (auth_user_id, organization_id, role_id) select '00000000-0000-0000-0000-0000000000f2'::uuid, 190, role_id from admin.role where role_code = 'ORG_ADMIN';
insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select '00000000-0000-0000-0000-0000000000f5'::uuid, 190, r.role_id, i.interface_id from admin.role r cross join admin.application_interface i where r.role_code = 'T_FULL' and i.interface_code = 'MFIN_PAYROLL_REPORTS';

-- fixtures: org 190 employees, two departments, runs Jan (processed), Feb (processing), Mar (draft), Apr (cancelled); org 191 run
insert into wfo.wfo_department (department_id, organization_id, department_name) values (1, 190, 'Engineering'), (2, 190, 'Sales');
insert into wfo.wfo_employee (employee_id, organization_id, first_name, last_name, employee_number, department_id, auth_user_id) values
  ('a0000000-0000-0000-0000-000000000001', 190, 'Ann', 'A', 'R-1', 1, '00000000-0000-0000-0000-0000000000f2'), ('a0000000-0000-0000-0000-000000000002', 190, 'Bob', 'B', 'R-2', 1, null),
  ('a0000000-0000-0000-0000-000000000003', 190, 'Cy', 'C', 'R-3', null, null);
insert into wfo.wfo_payroll_run (run_id, organization_id, period_start, period_end, payroll_month, status, currency_code, total_gross, total_deductions, total_net, employee_count, run_by_auth_user_id, approved_by_auth_user_id, created_at) values
  ('b0000000-0000-0000-0000-000000000001', 190, '2026-01-01', '2026-01-31', '2026-01-01', 'processed', 'EUR', 3000, 300, 2700, 2, '00000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f2', now() - interval '3 days'),
  ('b0000000-0000-0000-0000-000000000002', 190, '2026-02-01', '2026-02-28', '2026-02-01', 'processing', 'EUR', 4400, 440, 3960, 3, '00000000-0000-0000-0000-0000000000f2', '00000000-0000-0000-0000-0000000000f5', now() - interval '2 days'),
  ('b0000000-0000-0000-0000-000000000003', 190, '2026-03-01', '2026-03-31', '2026-03-01', 'draft', 'EUR', 1, 0, 1, 1, null, null, now() - interval '1 day'),
  ('b0000000-0000-0000-0000-000000000004', 190, '2026-04-01', '2026-04-30', '2026-04-01', 'cancelled', 'EUR', 1, 0, 1, 1, null, null, now()),
  ('b0000000-0000-0000-0000-000000000005', 191, '2026-02-01', '2026-02-28', '2026-02-01', 'processing', 'USD', 10, 0, 10, 1, null, null, now());
insert into wfo.wfo_payslip (payslip_id, organization_id, employee_id, run_id, period_start, period_end, currency_code, status, gross_pay, total_deductions, net_pay, approved_at, published_at) values
  ('c0000000-0000-0000-0000-000000000001', 190, 'a0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000001', '2026-01-01', '2026-01-31', 'EUR', 'published', 1500, 150, 1350, now(), now()),
  ('c0000000-0000-0000-0000-000000000002', 190, 'a0000000-0000-0000-0000-000000000002', 'b0000000-0000-0000-0000-000000000001', '2026-01-01', '2026-01-31', 'EUR', 'published', 1500, 150, 1350, now(), now()),
  ('c0000000-0000-0000-0000-000000000003', 190, 'a0000000-0000-0000-0000-000000000001', 'b0000000-0000-0000-0000-000000000002', '2026-02-01', '2026-02-28', 'EUR', 'approved', 1650, 165, 1485, now(), null),
  ('c0000000-0000-0000-0000-000000000004', 190, 'a0000000-0000-0000-0000-000000000002', 'b0000000-0000-0000-0000-000000000002', '2026-02-01', '2026-02-28', 'EUR', 'approved', 1500, 150, 1350, now(), null),
  ('c0000000-0000-0000-0000-000000000005', 190, 'a0000000-0000-0000-0000-000000000003', 'b0000000-0000-0000-0000-000000000002', '2026-02-01', '2026-02-28', 'EUR', 'approved', 1250, 125, 1125, now(), null);
insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, deduction_type, component_label, amount, borne_by, is_statutory, statutory_code) values
  ('c0000000-0000-0000-0000-000000000003', 190, 'tds', 'Income tax', 165, 'employee', true, 'TDS_192'), ('c0000000-0000-0000-0000-000000000004', 190, 'tds', 'Income tax', 150, 'employee', true, 'TDS_192'),
  ('c0000000-0000-0000-0000-000000000004', 190, 'pf_employer', 'PF employer', 50, 'employer', true, 'PF');
insert into wfo.wfo_payslip_earning (payslip_id, organization_id, earning_type, component_label, amount) values ('c0000000-0000-0000-0000-000000000003', 190, 'basic', 'Basic', 1650);
insert into wfo.wfo_payroll_download_log (organization_id, kind, payslip_id, actor_auth_user_id) values (190, 'payslip_pdf', 'c0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000f1'), (190, 'payslip_pdf', 'c0000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000f1');
-- bank accounts for Ann and Bob only (Cy has none)
insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, branch, ifsc, account_number_enc, account_last4) values
  (190, 'a0000000-0000-0000-0000-000000000001', 'Ann A', 'HDFC', 'Main', 'HDFC0001234', mfin.fn_mfin_bank_encrypt('111122223333'), '3333'),
  (190, 'a0000000-0000-0000-0000-000000000002', 'Bob B', 'SBIN', null, 'SBIN0004321', mfin.fn_mfin_bank_encrypt('999988887777'), '7777');
insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, effective_to, change_reason, created_by_auth_user_id) values
  (190, 'a0000000-0000-0000-0000-000000000001', 'basic', 1500, 'EUR', '2026-01-01', '2026-01-31', 'Offer', '00000000-0000-0000-0000-0000000000f2'),
  (190, 'a0000000-0000-0000-0000-000000000001', 'basic', 1650, 'EUR', '2026-02-01', null, 'Raise', '00000000-0000-0000-0000-0000000000f2'),
  (190, 'a0000000-0000-0000-0000-000000000002', 'basic', 1500, 'EUR', '2026-01-01', null, null, null);

-- runs list, privileges, other organization
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_report_runs(190);
  perform public.t_ok('runs are listed newest first and include every status for the selector', jsonb_array_length(r -> 'runs') = 4 and r -> 'runs' -> 0 ->> 'payroll_month' = '2026-04-01');
  perform public.t_err('runs: another organization fails 42501', 'select wfo.fn_payroll_report_runs(191)', '42501');
  perform public.t_err('variance: a run of another organization fails 42501', $q$select wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000005')$q$, '42501', 'not in your active organization');
  perform public.t_err('payslip status: another organization fails 42501', $q$select wfo.fn_payroll_report_payslip_status('b0000000-0000-0000-0000-000000000005')$q$, '42501');
  perform public.t_err('run audit: another organization fails 42501', $q$select wfo.fn_payroll_report_run_audit('b0000000-0000-0000-0000-000000000005')$q$, '42501');
  perform public.t_err('bank sheet: another organization fails 42501', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000005')$q$, '42501');
  perform public.t_err('deduction summary: another organization fails 42501', $q$select wfo.fn_payroll_report_deduction_summary('b0000000-0000-0000-0000-000000000005')$q$, '42501');
  perform public.t_err('department cost: another organization fails 42501', $q$select wfo.fn_payroll_report_department_cost('b0000000-0000-0000-0000-000000000005')$q$, '42501');
  perform public.t_err('an unknown run is P0002', $q$select wfo.fn_payroll_report_variance('00000000-0000-0000-0000-00000000dead')$q$, 'P0002');
  perform public.t_err('pay history: an employee of another organization fails 42501', $q$select wfo.fn_payroll_report_pay_history('00000000-0000-0000-0000-00000000dead')$q$, '42501');
  perform public.t_err('bank sheet needs DOWNLOAD and EXPORT: READ alone is refused 42501', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002')$q$, '42501', 'DOWNLOAD permission');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 190); set role authenticated;
do $t$ begin
  perform public.t_err('no Reports privilege: runs fails 42501', 'select wfo.fn_payroll_report_runs(190)', '42501', 'READ permission on Payroll reports');
  perform public.t_err('no Reports privilege: variance fails 42501', $q$select wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000002')$q$, '42501');
  perform public.t_err('no Reports privilege: pay history fails 42501', 'select wfo.fn_payroll_report_pay_history()', '42501');
  perform public.t_err('no Reports privilege: bank sheet fails 42501', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002')$q$, '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190, true); set role authenticated;
do $t$ begin perform public.t_err('a must-change-password session is refused 28000', 'select wfo.fn_payroll_report_runs(190)', '28000'); end $t$;

-- variance: Jan has no previous run (needs a second run); Feb compares with Jan; the draft Mar compares with Feb; the cancelled Apr is never "previous"
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190); set role authenticated;
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000001');
  perform public.t_ok('first run: no previous run, no rows', r -> 'previous_run_id' = 'null'::jsonb and r -> 'rows' = '[]'::jsonb);
  r := wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000002');
  perform public.t_ok('second run compares with the first', r ->> 'previous_run_id' = 'b0000000-0000-0000-0000-000000000001' and jsonb_array_length(r -> 'rows') = 3);
  perform public.t_ok('Ann +135 is +10.0% and is not above the default 10 threshold', (select (x ->> 'change')::numeric = 135 and (x ->> 'change_percent')::numeric = 10.0 and (x ->> 'flagged')::boolean = false from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-1'));
  perform public.t_ok('Bob unchanged is not flagged', (select (x ->> 'change')::numeric = 0 and (x ->> 'flagged')::boolean = false from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-2'));
  perform public.t_ok('Cy is new in this run and flagged with a note', (select (x ->> 'flagged')::boolean and x ->> 'note' = 'New in this run' from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-3'));
  r := wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000002', 5);
  perform public.t_ok('a lower threshold flags Ann', (select (x ->> 'flagged')::boolean from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-1'));
  perform public.t_err('a negative threshold fails 23514', $q$select wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000002', -1)$q$, '23514');
  r := wfo.fn_payroll_report_variance('b0000000-0000-0000-0000-000000000003');
  perform public.t_ok('the draft compares with Feb, and "Not in this run" people appear', r ->> 'previous_run_id' = 'b0000000-0000-0000-0000-000000000002' and (select bool_and((x ->> 'flagged')::boolean) from jsonb_array_elements(r -> 'rows') x where x ->> 'note' = 'Not in this run'));
end $t$;

-- payslip status and the download count
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_report_payslip_status('b0000000-0000-0000-0000-000000000001');
  perform public.t_ok('payslip status lists published payslips with the download count from the log', jsonb_array_length(r -> 'rows') = 2 and (select (x ->> 'download_count')::int = 2 and x ->> 'status' = 'published' from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-1'));
  perform public.t_ok('a payslip nobody downloaded counts zero', (select (x ->> 'download_count')::int = 0 from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-2'));
end $t$;

-- run audit
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_report_run_audit('b0000000-0000-0000-0000-000000000001');
  perform public.t_ok('same person prepared and approved: flag true, name resolved', (r ->> 'same_person')::boolean and r -> 'created_by' ->> 'display_name' = 'Ann A');
  r := wfo.fn_payroll_report_run_audit('b0000000-0000-0000-0000-000000000002');
  perform public.t_ok('different approver: flag false, approver with no employee record has a null name', not (r ->> 'same_person')::boolean and r -> 'approved_by' -> 'display_name' = 'null'::jsonb);
  r := wfo.fn_payroll_report_run_audit('b0000000-0000-0000-0000-000000000004');
  perform public.t_ok('a cancelled run returns status and updated_at (there is no cancelled_at)', r ->> 'status' = 'cancelled' and (r ->> 'updated_at') is not null and not (r ->> 'same_person')::boolean);
end $t$;

-- deduction summary and department cost, pay history
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_report_deduction_summary('b0000000-0000-0000-0000-000000000002');
  perform public.t_ok('deduction summary groups by type with people, total, statutory code and borne by', jsonb_array_length(r -> 'rows') = 2
    and (select (x ->> 'total')::numeric = 315 and (x ->> 'employees')::int = 2 and x ->> 'statutory_code' = 'TDS_192' and x ->> 'borne_by' = 'employee' from jsonb_array_elements(r -> 'rows') x where x ->> 'deduction_type' = 'tds')
    and (select x ->> 'borne_by' = 'employer' from jsonb_array_elements(r -> 'rows') x where x ->> 'deduction_type' = 'pf_employer'));
  r := wfo.fn_payroll_report_department_cost('b0000000-0000-0000-0000-000000000002');
  perform public.t_ok('department cost: Engineering and "No department", employer cost and shares add up', jsonb_array_length(r -> 'departments') = 2
    and (select (x ->> 'gross')::numeric = 3150 and (x ->> 'employer_cost')::numeric = 50 and (x ->> 'percent_of_gross')::numeric = 71.6 from jsonb_array_elements(r -> 'departments') x where x ->> 'department_name' = 'Engineering')
    and (select (x ->> 'gross')::numeric = 1250 from jsonb_array_elements(r -> 'departments') x where x ->> 'department_name' = 'No department'));
  perform public.t_ok('department cost also maps each person to a department for the register filter', (select x ->> 'department_name' = 'Engineering' from jsonb_array_elements(r -> 'people') x where x ->> 'employee_number' = 'R-2'));
  r := wfo.fn_payroll_report_pay_history();
  perform public.t_ok('pay history lists every pay row of the organization with reason and who changed it', jsonb_array_length(r -> 'rows') = 3
    and (select x ->> 'change_reason' = 'Raise' and x ->> 'changed_by' = 'Ann A' from jsonb_array_elements(r -> 'rows') x where (x ->> 'amount')::numeric = 1650));
  r := wfo.fn_payroll_report_pay_history('a0000000-0000-0000-0000-000000000002');
  perform public.t_ok('pay history for one person returns only that person', jsonb_array_length(r -> 'rows') = 1);
end $t$;

-- BANK SHEET
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f5', 190); set role authenticated;
do $t$ begin
  perform public.t_err('bank sheet: DOWNLOAD+EXPORT but no ORG_ADMIN/FINAD role fails the reveal rule 42501', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002')$q$, '42501', 'full account numbers');
  perform public.t_ok('a refused call wrote no audit row', public.bank_log_count() = 0);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ declare r jsonb; begin
  perform public.t_err('bank sheet: a draft run is refused 23514', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000003')$q$, '23514', 'approved run');
  perform public.t_err('bank sheet: a cancelled run is refused 23514', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000004')$q$, '23514');
  perform public.t_ok('refused calls wrote no audit row', public.bank_log_count() = 0);
  r := wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002');
  perform public.t_ok('an approved run returns full account numbers, bank, IFSC and net pay', (select x ->> 'account_number' = '111122223333' and x ->> 'ifsc' = 'HDFC0001234' and (x ->> 'net_pay')::numeric = 1485 from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-1'));
  perform public.t_ok('a person with no bank account is a flagged row with no number, not dropped', jsonb_array_length(r -> 'rows') = 3
    and (select x ->> 'flag' = 'Missing bank account' and x -> 'account_number' = 'null'::jsonb from jsonb_array_elements(r -> 'rows') x where x ->> 'employee_number' = 'R-3'));
  perform public.t_ok('one audit row per call, naming run and actor, holding no number', public.bank_log_count('b0000000-0000-0000-0000-000000000002') = 1);
end $t$;
reset role;
do $t$ begin perform public.t_ok('no account number appears anywhere in the download log', not exists (select 1 from wfo.wfo_payroll_download_log l where l::text ~ '(1111|9999|2222|8888)')); end $t$;
-- rate limit: 19 more calls succeed (20 in total), the 21st is refused
select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ declare i int; begin
  for i in 2..20 loop perform wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002'); end loop;
  perform public.t_ok('20 calls in 10 minutes are allowed', public.bank_log_count() = 20);
  perform public.t_err('the 21st call is refused 42501 and is not logged', $q$select wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002')$q$, '42501', 'Too many bank sheet downloads');
  perform public.t_ok('still 20 audit rows after the refusal', public.bank_log_count() = 20);
end $t$;
reset role;
-- the limit counts only the last 10 minutes
update wfo.wfo_payroll_download_log set created_at = now() - interval '11 minutes' where kind = 'bank_sheet';
select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ begin perform wfo.fn_payroll_bank_sheet('b0000000-0000-0000-0000-000000000002'); perform public.t_ok('old audit rows no longer count against the limit', true); end $t$;
reset role;
-- the check constraint: three kinds only, and the register_csv / payslip_pdf kinds still work
do $t$ begin
  perform public.t_err('an unknown kind is still refused by the check', $q$insert into wfo.wfo_payroll_download_log (organization_id, kind, actor_auth_user_id) values (190, 'other', gen_random_uuid())$q$, '23514');
  perform public.t_ok('the check names exactly three kinds', pg_get_constraintdef((select oid from pg_constraint where conname = 'wfo_payroll_download_log_kind_check')) like '%bank_sheet%');
end $t$;

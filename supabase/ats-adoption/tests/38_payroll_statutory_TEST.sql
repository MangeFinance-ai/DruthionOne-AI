-- LOCAL DATABASE ONLY. Tests for file 38. Chain: runall.sh, people_stubs.sql, 27, 28, 31, payroll_s3_s6_helpers.sql, 38, this file.
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, interface_type, route, component_key, is_navigable, display_order)
  values (4, 26, null, 'MFIN_PAYROLL_STATUTORY', 'Taxes and statutory', 'stand-in', true, 'PAGE', '/mfin/payroll/statutory', 'mfin.payroll.statutory', true, 20);
select public.grant_test_roles(array['MFIN_PAYROLL_STATUTORY']);
insert into wfo.wfo_employee (employee_id, organization_id, first_name, last_name, employee_number) values ('a0000000-0000-0000-0000-000000000001', 190, 'Ann', 'A', 'S-1');

-- runs, all relative to today so the status cases hold on any day: M-3 (overdue), M+1 (upcoming), M-2 (no rule), Feb 2027 (day cap), plus a draft and a cancelled run that must never count
create temp table m as select date_trunc('month', current_date)::date as m0;
insert into wfo.wfo_payroll_run (run_id, organization_id, period_start, period_end, payroll_month, status, currency_code, total_gross, total_deductions, total_net, employee_count)
  select r.id::uuid, r.org, r.ms, (r.ms + interval '1 month - 1 day')::date, r.ms, r.st, 'EUR', 1, 0, 1, 1 from (values
    ('d0000000-0000-0000-0000-000000000001', 190, (select m0 - interval '3 months' from m)::date, 'processing'),
    ('d0000000-0000-0000-0000-000000000002', 190, (select m0 + interval '1 month' from m)::date, 'processing'),
    ('d0000000-0000-0000-0000-000000000003', 190, (select m0 - interval '2 months' from m)::date, 'processed'),
    ('d0000000-0000-0000-0000-000000000004', 190, date '2027-02-01', 'processing'),
    ('d0000000-0000-0000-0000-000000000005', 190, (select m0 - interval '5 months' from m)::date, 'draft'),
    ('d0000000-0000-0000-0000-000000000006', 190, (select m0 - interval '4 months' from m)::date, 'cancelled'),
    ('d0000000-0000-0000-0000-000000000007', 191, (select m0 - interval '3 months' from m)::date, 'processing')) r(id, org, ms, st);
insert into wfo.wfo_payslip (payslip_id, organization_id, employee_id, run_id, period_start, period_end, currency_code, status, gross_pay, total_deductions, net_pay)
  select md5('slip' || r.run_id::text)::uuid, r.organization_id, 'a0000000-0000-0000-0000-000000000001', r.run_id, r.period_start, r.period_end, 'EUR', 'approved', 1, 0, 1 from wfo.wfo_payroll_run r where r.organization_id = 190;
create function pg_temp.line(p_run text, p_type text, p_amount numeric, p_by text, p_code text) returns void language sql as $$
  insert into wfo.wfo_payslip_deduction (payslip_id, organization_id, deduction_type, component_label, amount, borne_by, is_statutory, statutory_code)
  select s.payslip_id, 190, p_type, p_type, p_amount, p_by, p_code is not null, p_code from wfo.wfo_payslip s where s.run_id = p_run::uuid $$;
select pg_temp.line('d0000000-0000-0000-0000-000000000001', 'tds', 800, 'employee', 'TDS_192');
select pg_temp.line('d0000000-0000-0000-0000-000000000001', 'other', 77, 'employee', 'OTHERX');          -- a code no authority maps: never counted
select pg_temp.line('d0000000-0000-0000-0000-000000000002', 'tds', 500, 'employee', 'TDS_192');
select pg_temp.line('d0000000-0000-0000-0000-000000000002', 'pt', 100, 'employee', 'PT');
select pg_temp.line('d0000000-0000-0000-0000-000000000003', 'pt', 100, 'employee', 'PT');
select pg_temp.line('d0000000-0000-0000-0000-000000000004', 'pf_employer', 50, 'employer', 'PF');
select pg_temp.line('d0000000-0000-0000-0000-000000000004', 'pf_employee', 40, 'employee', 'PF');
select pg_temp.line('d0000000-0000-0000-0000-000000000005', 'tds', 9999, 'employee', 'TDS_192');          -- draft: never counted
select pg_temp.line('d0000000-0000-0000-0000-000000000006', 'tds', 8888, 'employee', 'TDS_192');          -- cancelled: never counted
insert into wfo.wfo_payslip (payslip_id, organization_id, employee_id, run_id, period_start, period_end, currency_code, status, gross_pay, total_deductions, net_pay)
  values ('e0000000-0000-0000-0000-000000000099', 191, 'a0000000-0000-0000-0000-000000000001', 'd0000000-0000-0000-0000-000000000007', date '2026-01-01', date '2026-01-31', 'USD', 'approved', 1, 0, 1);

set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('no authority: no obligations, and the one draft is mentioned but not counted', r -> 'rows' = '[]'::jsonb and (r ->> 'draft_runs')::int = 1 and r ->> 'currency_code' = 'EUR');
end $t$;

-- authorities: privileges and validation
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190); set role authenticated;
do $t$ begin
  perform public.t_err('READ-only user cannot create an authority (CREATE)', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"X"}')$q$, '42501', 'CREATE permission');
  perform public.t_err('direct insert into the authority table is refused', $q$insert into wfo.wfo_payroll_authority (organization_id, name) values (190, 'X')$q$, '42501');
  perform public.t_err('READ-only user cannot record a payment (UPDATE)', $q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000001', gen_random_uuid(), '{}')$q$, '42501', 'UPDATE permission');
  perform public.t_err('READ-only user cannot void (UPDATE)', $q$select wfo.fn_payroll_statutory_void(190, 'payment', gen_random_uuid(), 'x')$q$, '42501');
  perform public.t_err('READ-only user cannot record a filing (UPDATE)', $q$select wfo.fn_payroll_statutory_record_filing(190, gen_random_uuid(), '{}')$q$, '42501');
  perform public.t_ok('READ-only user can read the obligations', wfo.fn_payroll_statutory_obligations(190) is not null);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ declare a jsonb; begin
  perform public.t_err('an empty name is refused 23514', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"  "}')$q$, '23514', 'name');
  perform public.t_err('due day 32 is refused 23514', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"X","payment_due_day":32}')$q$, '23514');
  perform public.t_err('month offset 2 is refused 23514', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"X","payment_due_day":5,"payment_due_month_offset":2}')$q$, '23514');
  perform public.t_err('an unknown return frequency is refused 23514', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"X","return_frequency":"weekly"}')$q$, '23514');
  perform public.t_err('codes that are not a list are refused 23514', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"X","statutory_codes":"PT"}')$q$, '23514');
  perform public.t_err('another organization fails 42501', $q$select wfo.fn_payroll_statutory_save_authority(191, null, '{"name":"X"}')$q$, '42501');
  a := wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"Income tax dept","statutory_codes":["tds_192"," "],"payment_due_day":15,"payment_due_month_offset":1,"return_frequency":"quarterly","registration_label":"TAN","registration_number":"HYDA12345B"}');
  perform public.t_ok('an authority is created with codes upper-cased and blanks dropped', a -> 'statutory_codes' = '["TDS_192"]'::jsonb and (a ->> 'payment_due_day')::int = 15 and a ->> 'registration_number' = 'HYDA12345B');
  perform wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"State professional tax","statutory_codes":["PT"]}');
  perform wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"Provident fund","statutory_codes":["PF"],"payment_due_day":31,"payment_due_month_offset":0}');
  perform public.t_err('a duplicate name (any case) is refused 23505', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"INCOME TAX DEPT"}')$q$, '23505', 'already exists');
  perform public.t_err('a code already on another active authority is refused 23505', $q$select wfo.fn_payroll_statutory_save_authority(190, null, '{"name":"Other","statutory_codes":["PT"]}')$q$, '23505', 'one authority');
  perform public.t_err('updating an authority of another organization fails P0002', $q$select wfo.fn_payroll_statutory_save_authority(190, gen_random_uuid(), '{"name":"Z"}')$q$, 'P0002');
end $t$;

-- obligations
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('five obligations: income tax on 2 runs, PT on 2, PF on 1; only approved runs with mapped lines', jsonb_array_length(r -> 'rows') = 5);
  perform public.t_ok('drafts and cancelled runs never count (no row for their runs, no 9999 or 8888 amount)', not exists (select 1 from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' in ('d0000000-0000-0000-0000-000000000005', 'd0000000-0000-0000-0000-000000000006') or (x ->> 'amount_owed_employee')::numeric in (9999, 8888)));
  perform public.t_ok('an unmapped code is not counted: the M-3 income tax owed is 800, not 877', (select (x ->> 'amount_owed_employee')::numeric = 800 from jsonb_array_elements(r -> 'rows') x where x ->> 'authority_name' = 'Income tax dept' and x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001'));
  perform public.t_ok('a past due date with nothing paid is overdue', (select x ->> 'status' = 'overdue' from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept'));
  perform public.t_ok('a far due date is upcoming', (select x ->> 'status' = 'upcoming' from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000002' and x ->> 'authority_name' = 'Income tax dept'));
  perform public.t_ok('an authority with no due-date rule is rule_missing and has a null due date', (select x ->> 'status' = 'rule_missing' and x -> 'due_date' = 'null'::jsonb from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000003' and x ->> 'authority_name' = 'State professional tax'));
  perform public.t_ok('employee and employer amounts are summed separately (PF Feb 2027: 40 and 50)', (select (x ->> 'amount_owed_employee')::numeric = 40 and (x ->> 'amount_owed_employer')::numeric = 50 from jsonb_array_elements(r -> 'rows') x where x ->> 'authority_name' = 'Provident fund'));
  perform public.t_ok('a due day of 31 is capped to the month''s last day (28 Feb 2027)', (select x ->> 'due_date' = '2027-02-28' from jsonb_array_elements(r -> 'rows') x where x ->> 'authority_name' = 'Provident fund'));
  perform public.t_ok('the due date for offset 1 day 15 is the 15th of the next month', (select (x ->> 'due_date')::date = ((x ->> 'payroll_month')::date + interval '1 month + 14 days')::date from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept'));
  r := wfo.fn_payroll_statutory_obligations(190, 365);
  perform public.t_ok('a wide due-soon window turns an upcoming obligation into due_soon', (select x ->> 'status' = 'due_soon' from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000002' and x ->> 'authority_name' = 'Income tax dept'));
  perform public.t_err('days above 365 are refused 23514', 'select wfo.fn_payroll_statutory_obligations(190, 999)', '23514');
  perform public.t_err('another organization fails 42501', 'select wfo.fn_payroll_statutory_obligations(191)', '42501');
end $t$;

-- payments
do $t$ declare tds uuid; pay jsonb; r jsonb; pid uuid; begin
  select authority_id into tds from wfo.wfo_payroll_authority where name = 'Income tax dept';
  perform public.t_err('a payment on a DRAFT run is refused 23514 with the specified message', format($q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000005', %L, '{"amount":10,"paid_on":"2026-01-01","reference_number":"X"}')$q$, tds), '23514', 'Payments can only be recorded for an approved run');
  perform public.t_err('a payment on a cancelled run is refused 23514', format($q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000006', %L, '{"amount":10,"paid_on":"2026-01-01","reference_number":"X"}')$q$, tds), '23514');
  perform public.t_err('a run of another organization fails 42501', format($q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000007', %L, '{"amount":10,"paid_on":"2026-01-01","reference_number":"X"}')$q$, tds), '42501');
  perform public.t_err('an unknown run is P0002', format($q$select wfo.fn_payroll_statutory_record_payment(190, gen_random_uuid(), %L, '{}')$q$, tds), 'P0002');
  perform public.t_err('amount zero is refused 23514', format($q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000001', %L, '{"amount":0,"paid_on":"2026-01-01","reference_number":"X"}')$q$, tds), '23514', 'above zero');
  perform public.t_err('a missing reference is refused 23514', format($q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000001', %L, '{"amount":10,"paid_on":"2026-01-01","reference_number":"  "}')$q$, tds), '23514', 'reference');
  perform public.t_err('a bad date is refused 23514', format($q$select wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000001', %L, '{"amount":10,"paid_on":"soon","reference_number":"X"}')$q$, tds), '23514', 'date');
  pay := wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000001', tds, '{"amount":300,"paid_on":"2026-01-10","reference_number":"CH-1","bank_account_note":"HDFC"}');
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('a part payment leaves it overdue, with the paid amount shown', (select x ->> 'status' = 'overdue' and (x ->> 'amount_paid')::numeric = 300 from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept'));
  pay := wfo.fn_payroll_statutory_record_payment(190, 'd0000000-0000-0000-0000-000000000001', tds, '{"amount":500,"paid_on":"2026-01-12","reference_number":"CH-2"}');
  pid := (pay ->> 'payment_id')::uuid;
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('several payments are summed and the obligation is Paid', (select x ->> 'status' = 'paid' and (x ->> 'amount_paid')::numeric = 800 and jsonb_array_length(x -> 'payments') = 2 from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept'));
  perform public.t_err('a void without a reason is refused 23514', format('select wfo.fn_payroll_statutory_void(190, ''payment'', %L, ''   '')', pid), '23514', 'reason');
  perform public.t_err('a void of an unknown kind is refused 23514', format('select wfo.fn_payroll_statutory_void(190, ''other'', %L, ''x'')', pid), '23514');
  perform wfo.fn_payroll_statutory_void(190, 'payment', pid, 'Wrong challan');
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('a voided payment returns the obligation to unpaid and the row is KEPT, marked voided with the reason',
    (select x ->> 'status' = 'overdue' and (x ->> 'amount_paid')::numeric = 300 and jsonb_array_length(x -> 'payments') = 2 and (select count(*) from jsonb_array_elements(x -> 'payments') p where p ->> 'status' = 'voided' and p ->> 'void_reason' = 'Wrong challan') = 1
     from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept'));
  perform public.t_ok('the voided row still exists in the table', (select count(*) from wfo.wfo_payroll_statutory_payment where status = 'voided') = 1);
  perform public.t_err('voiding twice is refused 23514', format('select wfo.fn_payroll_statutory_void(190, ''payment'', %L, ''again'')', pid), '23514', 'already voided');
end $t$;

-- filings
do $t$ declare tds uuid; f jsonb; r jsonb; begin
  select authority_id into tds from wfo.wfo_payroll_authority where name = 'Income tax dept';
  perform public.t_err('a filing with no acknowledgement is refused 23514', format($q$select wfo.fn_payroll_statutory_record_filing(190, %L, '{"period_start":"2026-01-01","period_end":"2026-03-31","filed_on":"2026-04-10","acknowledgement_number":""}')$q$, tds), '23514', 'acknowledgement');
  perform public.t_err('a period ending before it starts is refused 23514', format($q$select wfo.fn_payroll_statutory_record_filing(190, %L, '{"period_start":"2026-03-31","period_end":"2026-01-01","filed_on":"2026-04-10","acknowledgement_number":"A"}')$q$, tds), '23514');
  f := wfo.fn_payroll_statutory_record_filing(190, tds, format('{"period_start":"%s","period_end":"%s","filed_on":"%s","acknowledgement_number":"ACK-1"}', (date_trunc('month', current_date) - interval '6 months')::date, (date_trunc('month', current_date) + interval '2 months')::date - 1, current_date)::jsonb);
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('a filing whose period covers the month marks the row filed and counts this year', (select x ->> 'filing_status' = 'filed' and x ->> 'acknowledgement_number' = 'ACK-1' from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept') and (r ->> 'filed_this_year')::int = 1);
  perform public.t_ok('a month outside the period is not filed', (select x ->> 'filing_status' = 'not_filed' from jsonb_array_elements(r -> 'rows') x where x ->> 'authority_name' = 'Provident fund'));
  perform wfo.fn_payroll_statutory_void(190, 'filing', (f ->> 'filing_id')::uuid, 'Filed in error');
  r := wfo.fn_payroll_statutory_obligations(190);
  perform public.t_ok('voiding the filing makes it not filed again, and the row is kept', (select x ->> 'filing_status' = 'not_filed' from jsonb_array_elements(r -> 'rows') x where x ->> 'run_id' = 'd0000000-0000-0000-0000-000000000001' and x ->> 'authority_name' = 'Income tax dept')
    and (r ->> 'filed_this_year')::int = 0 and (select count(*) from wfo.wfo_payroll_statutory_filing where status = 'voided') = 1);
end $t$;

-- payment sheet: READ + EXPORT, one authority, no personal data
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f3', 190); set role authenticated;
do $t$ declare tds uuid; begin
  select authority_id into tds from wfo.wfo_payroll_authority where name = 'Income tax dept';
  perform public.t_err('READ + UPDATE without EXPORT cannot get the payment sheet 42501', format('select wfo.fn_payroll_statutory_payment_sheet(190, %L, date ''2020-01-01'', date ''2030-01-01'')', tds), '42501', 'EXPORT permission');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ declare tds uuid; s jsonb; begin
  select authority_id into tds from wfo.wfo_payroll_authority where name = 'Income tax dept';
  s := wfo.fn_payroll_statutory_payment_sheet(190, tds, date '2020-01-01', date '2030-01-01');
  perform public.t_ok('the sheet holds only that authority''s obligations, with its registration number', s ->> 'authority_name' = 'Income tax dept' and s ->> 'registration_number' = 'HYDA12345B' and jsonb_array_length(s -> 'rows') = 2
    and not exists (select 1 from jsonb_array_elements(s -> 'rows') x where x ->> 'authority_name' <> 'Income tax dept'));
  perform public.t_ok('the sheet holds no personal data', s::text !~* '(first_name|last_name|employee_id|employee_number|display_name|email|payslip)');
  perform public.t_ok('the date range filters months', jsonb_array_length(wfo.fn_payroll_statutory_payment_sheet(190, tds, date '2020-01-01', date '2020-12-31') -> 'rows') = 0);
  perform public.t_err('a range that ends before it starts is refused 23514', format('select wfo.fn_payroll_statutory_payment_sheet(190, %L, date ''2026-02-01'', date ''2026-01-01'')', tds), '23514');
  perform public.t_err('an authority of another organization fails P0002', 'select wfo.fn_payroll_statutory_payment_sheet(190, gen_random_uuid(), date ''2026-01-01'', date ''2026-02-01'')', 'P0002');
end $t$;

-- the other organization and the table API
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f4', 191); set role authenticated;
do $t$ begin
  perform public.t_ok('organization 191 sees none of organization 190''s authorities, payments or filings', (select count(*) from wfo.wfo_payroll_authority) = 0 and (select count(*) from wfo.wfo_payroll_statutory_payment) = 0 and (select count(*) from wfo.wfo_payroll_statutory_filing) = 0);
  perform public.t_err('and cannot read organization 190''s obligations', 'select wfo.fn_payroll_statutory_obligations(190)', '42501');
  perform public.t_ok('organization 191 has no obligations of its own', wfo.fn_payroll_statutory_obligations(191) -> 'rows' = '[]'::jsonb);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190); set role authenticated;
do $t$ begin
  perform public.t_ok('a READ user can select the authority table through RLS', (select count(*) from wfo.wfo_payroll_authority) = 3);
  perform public.t_err('and cannot delete from it', 'delete from wfo.wfo_payroll_authority', '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 190); set role authenticated;
do $t$ begin
  perform public.t_err('no privilege fails 42501', 'select wfo.fn_payroll_statutory_obligations(190)', '42501', 'READ permission');
  perform public.t_ok('no privilege sees no rows in the table', (select count(*) from wfo.wfo_payroll_authority) = 0);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190, true); set role authenticated;
do $t$ begin perform public.t_err('a must-change-password session is refused 28000', 'select wfo.fn_payroll_statutory_obligations(190)', '28000'); end $t$;
reset role;

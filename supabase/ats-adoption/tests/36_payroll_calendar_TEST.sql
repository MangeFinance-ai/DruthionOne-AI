-- LOCAL DATABASE ONLY. Tests for file 36 (the pay calendar). Chain: runall.sh, people_stubs.sql, 27, 28, 31, payroll_s3_s6_helpers.sql, 36, this file.
-- MFIN_PAYROLL_SETUP does not exist until file 40, so a stand-in row is inserted (the same INSERT shape as file 34), then the test roles are granted on it.
insert into admin.application_interface (application_id, module_id, parent_interface_id, interface_code, interface_name, interface_description, status, interface_type, route, component_key, is_navigable, display_order)
  values (4, 26, null, 'MFIN_PAYROLL_SETUP', 'Setup', 'stand-in', true, 'PAGE', '/mfin/payroll/setup', 'mfin.payroll.setup', true, 40),
         (4, 26, null, 'MFIN_PAYROLL_HOME', 'Payroll home', 'stand-in', true, 'PAGE', '/mfin/payroll', 'mfin.payroll.home', true, 5);
select public.grant_test_roles(array['MFIN_PAYROLL_SETUP', 'MFIN_PAYROLL_HOME']);

-- no calendar saved: the periods function returns ZERO rows (screens fall back to the calendar-month rule and say so)
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ begin
  perform public.t_ok('no calendar saved: zero periods', (select count(*) from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-01', 5)) = 0);
  perform public.t_err('a read-only user cannot save (no CREATE)', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day"}')$q$, '42501', 'CREATE permission on Payroll setup');
  perform public.t_err('direct insert is refused (no write grant)', $q$insert into wfo.wfo_payroll_calendar (organization_id, pay_date_rule) values (190, 'last_day')$q$, '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 190); set role authenticated;
do $t$ begin
  perform public.t_err('a user with no Payroll privilege cannot save', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day"}')$q$, '42501');
  perform public.t_err('a user with no Payroll privilege cannot read the periods', $q$select * from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-01', 5)$q$, '42501', 'READ permission on Payroll');
end $t$;

-- save by a user with CREATE
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ declare r jsonb; begin
  perform public.t_err('fixed_day without a day is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"fixed_day"}')$q$, '23514', 'pay day from 1 to 28');
  perform public.t_err('pay day 29 is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"fixed_day","pay_day":29}')$q$, '23514');
  perform public.t_err('pay day that is not a number is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"fixed_day","pay_day":"abc"}')$q$, '23514', 'whole number');
  perform public.t_err('cut-off 0 is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day","cutoff_day":0}')$q$, '23514');
  perform public.t_err('reminder days 31 is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day","reminder_days":31}')$q$, '23514');
  perform public.t_err('an unknown rule is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"whenever"}')$q$, '23514', 'Choose how the pay date');
  perform public.t_err('a null payload is refused 23514', $q$select wfo.fn_wfo_save_payroll_calendar(190, null)$q$, '23514');
  perform public.t_err('another organization fails 42501', $q$select wfo.fn_wfo_save_payroll_calendar(191, '{"pay_date_rule":"last_day"}')$q$, '42501', 'not in your active organization');
  perform public.t_ok('nothing was saved by the refused calls', (select count(*) from wfo.wfo_payroll_calendar) = 0);
  r := wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"fixed_day","pay_day":28,"cutoff_day":20,"reminder_days":3}');
  perform public.t_ok('a fixed-day calendar is created', r ->> 'pay_date_rule' = 'fixed_day' and (r ->> 'pay_day')::int = 28 and (r ->> 'cutoff_day')::int = 20 and (r ->> 'reminder_days')::int = 3);
  perform public.t_ok('the next five periods carry the cut-off and pay dates', (select count(*) from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-15', 5)) = 5
    and (select period_start = date '2026-11-01' and period_end = date '2026-11-30' and cutoff_date = date '2026-11-20' and pay_date = date '2026-11-28' from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-15', 5) order by period_start limit 1)
    and (select max(period_start) = date '2027-03-01' from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-15', 5)));
  perform public.t_err('a count of 0 is refused 23514', $q$select * from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-01', 0)$q$, '23514');
  perform public.t_err('a count of 25 is refused 23514', $q$select * from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-01', 25)$q$, '23514');
end $t$;

-- a second save UPDATES the same row (one calendar per organization); a user without UPDATE is refused
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190); set role authenticated;
do $t$ begin
  perform public.t_err('a user with READ but not UPDATE cannot change it', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day"}')$q$, '42501', 'UPDATE permission on Payroll setup');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190); set role authenticated;
do $t$ declare r jsonb; begin
  r := wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_working_day","pay_day":15}');
  perform public.t_ok('a second save updates the one row and clears the pay day and cut-off it no longer uses', (select count(*) from wfo.wfo_payroll_calendar where organization_id = 190) = 1
    and r ->> 'pay_date_rule' = 'last_working_day' and r -> 'pay_day' = 'null'::jsonb and r -> 'cutoff_day' = 'null'::jsonb);
  perform public.t_ok('the second save stamped updated_by', (select updated_by_auth_user_id = '00000000-0000-0000-0000-0000000000f2' from wfo.wfo_payroll_calendar where organization_id = 190));
end $t$;
do $t$ begin
  -- last working day: Jan 2026 ends on a Saturday (31st) -> Fri 30th; Aug 2025 ends on a Sunday (31st) -> Fri 29th; Apr 2026 ends on a Thursday -> the 30th itself
  perform public.t_ok('last working day of a month ending Saturday is the Friday before', (select pay_date from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-01-01', 1)) = date '2026-01-30');
  perform public.t_ok('last working day of a month ending Sunday is the Friday before', (select pay_date from wfo.fn_wfo_payroll_calendar_periods(190, date '2025-08-01', 1)) = date '2025-08-29');
  perform public.t_ok('last working day of a month ending on a weekday is that day', (select pay_date from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-04-01', 1)) = date '2026-04-30');
  perform public.t_ok('a leap February is handled', (select period_end from wfo.fn_wfo_payroll_calendar_periods(190, date '2028-02-10', 1)) = date '2028-02-29');
  perform public.t_ok('no cut-off is stored as null', (select cutoff_date is null from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-04-01', 1)));
end $t$;
do $t$ declare r jsonb; begin
  r := wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day","cutoff_day":"15"}');
  perform public.t_ok('last_day gives the month end and a cut-off given as text is accepted', (select pay_date = date '2026-02-28' and cutoff_date = date '2026-02-15' from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-02-01', 1)));
end $t$;

-- the other organization neither sees nor reads this calendar
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f4', 191); set role authenticated;
do $t$ begin
  perform public.t_ok('another organization sees zero periods and zero rows', (select count(*) from wfo.fn_wfo_payroll_calendar_periods(191, date '2026-11-01', 5)) = 0 and (select count(*) from wfo.wfo_payroll_calendar) = 0);
  perform public.t_err('and cannot read organization 190''s periods', $q$select * from wfo.fn_wfo_payroll_calendar_periods(190, date '2026-11-01', 5)$q$, '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000f2', 190, true); set role authenticated;
do $t$ begin perform public.t_err('a must-change-password session is refused 28000', $q$select wfo.fn_wfo_save_payroll_calendar(190, '{"pay_date_rule":"last_day"}')$q$, '28000'); end $t$;
reset role;

-- fn_payroll_setup_summary: the read-only Setup sections (the plan said two functions; this third one is why an MFIN user never reads wfo tables or the invoice template table)
insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, percentage, borne_by, is_statutory, statutory_code, display_order)
  values (190, 'deduction', 'tds', 'Income tax', 'percentage_of_gross', 18, 'employee', true, 'TDS_192', 2), (190, 'earning', 'basic', 'Basic', 'manual', null, null, false, null, 1);
insert into wfo.wfo_employee (organization_id, first_name, last_name, employee_number) values (190, 'A', 'B', 'T-1'), (190, 'C', 'D', 'T-2');
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000f1', 190);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_setup_summary(190);
  perform public.t_ok('setup summary lists the config rows, earnings first', jsonb_array_length(r -> 'components') = 2 and r -> 'components' -> 0 ->> 'component_type' = 'basic' and r -> 'components' -> 1 ->> 'statutory_code' = 'TDS_192');
  perform public.t_ok('no PAYROLL template means template is null (the basic payslip)', r -> 'template' = 'null'::jsonb);
  perform public.t_ok('active employees are counted and the saved calendar is returned', (r ->> 'active_employees')::int = 2 and r -> 'calendar' ->> 'pay_date_rule' = 'last_day');
  perform public.t_ok('the summary carries no personal data', r::text !~* '(first_name|last_name|employee_number|email)');
  perform public.t_err('another organization fails 42501', 'select wfo.fn_payroll_setup_summary(191)', '42501', 'not in your active organization');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 190); set role authenticated;
do $t$ begin perform public.t_err('no MFIN_PAYROLL_SETUP READ fails 42501', 'select wfo.fn_payroll_setup_summary(190)', '42501', 'READ permission on Payroll setup'); end $t$;
reset role;
insert into mfin.legal_entity (id, organization_id) select gen_random_uuid(), 190 where not exists (select 1 from mfin.legal_entity where organization_id = 190);
insert into mfin.invoice_template (organization_id, legal_entity_id, template_code, template_name, template_type, layout_code, issuer_display_name, issuer_address_lines, footer_text, is_default, status)
  select 190, id, 'P1', 'Payslip', 'PAYROLL', 'PAYSLIP', 'Test Co', array['Line 1', 'Line 2'], 'Footer', true, 'ACTIVE' from mfin.legal_entity where organization_id = 190 limit 1;
select public.as_user('00000000-0000-0000-0000-0000000000f1', 190); set role authenticated;
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_setup_summary(190);
  perform public.t_ok('an active PAYROLL template is returned with its header text', r -> 'template' ->> 'issuer_display_name' = 'Test Co' and r -> 'template' -> 'issuer_address_lines' = '["Line 1", "Line 2"]'::jsonb);
end $t$;
reset role;

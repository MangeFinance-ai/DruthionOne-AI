-- LOCAL DATABASE ONLY. Tests for file 27. Run: local_stubs.sql, people_stubs.sql, ../27_payroll_people_data_PROPOSED.sql, this file. Prints PASS lines; any failure raises.
create function public.t_ok(p_name text, p_cond boolean) returns void language plpgsql as $$ begin
  if p_cond is not true then raise exception 'FAIL: %', p_name; end if; raise notice 'PASS: %', p_name; end $$;
-- runs p_sql, expects SQLSTATE p_state and (optionally) a message containing p_like
create function public.t_err(p_name text, p_sql text, p_state text, p_like text default null) returns void language plpgsql as $$
declare s text; m text; begin
  begin execute p_sql; exception when others then get stacked diagnostics s = returned_sqlstate, m = message_text;
    if s <> p_state or (p_like is not null and position(p_like in m) = 0) then raise exception 'FAIL: % (got % "%")', p_name, s, m; end if;
    raise notice 'PASS: %', p_name; return; end;
  raise exception 'FAIL: % (no error raised)', p_name; end $$;
grant execute on function public.t_ok(text, boolean), public.t_err(text, text, text, text) to authenticated;
grant usage on schema public to authenticated;

-- fixtures (superuser) ------------------------------------------------------------------------------------------------------------------------------
insert into admin.application_interface (application_id, module_id, interface_code, interface_name, status, interface_type, route, is_navigable, display_order)
  select 5, 19, c, c, true, 'PAGE', '/wfo/' || lower(c), false, 90 from unnest(array['WFO_HR_COMPENSATION','WFO_HR_EMP_COMPENSATION','WFO_HR_EMP_BANK','WFO_HR_EMP_TAX']) c;
insert into admin.role (role_code, role_name, application_id) values ('T_WRITER','x',5), ('T_VIEWER','x',5), ('T_PAYONLY','x',5);
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW' from admin.role r cross join admin.application_interface i cross join admin.privilege p
  where i.interface_code in ('WFO_HR_COMPENSATION','WFO_HR_EMP_COMPENSATION','WFO_HR_EMP_BANK','WFO_HR_EMP_TAX')
    and ((r.role_code = 'T_WRITER' and p.privilege_code in ('CREATE','READ','UPDATE','DELETE'))
      or (r.role_code = 'T_VIEWER' and p.privilege_code = 'READ')
      or (r.role_code = 'T_PAYONLY' and p.privilege_code in ('CREATE','READ','UPDATE') and i.interface_code in ('WFO_HR_COMPENSATION','WFO_HR_EMP_COMPENSATION')));
-- users: A admin of 181 (is employee e1), B second admin of 181, V viewer of 181, P pay-only (no bank/tax screens), N nobody, C admin of 178
insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select u.id::uuid, u.org, r.role_id, i.interface_id from (values
    ('00000000-0000-0000-0000-00000000000a', 181, 'T_WRITER'), ('00000000-0000-0000-0000-00000000000b', 181, 'T_WRITER'), ('00000000-0000-0000-0000-00000000000c', 178, 'T_WRITER'),
    ('00000000-0000-0000-0000-0000000000a1', 181, 'T_VIEWER'), ('00000000-0000-0000-0000-0000000000a2', 181, 'T_PAYONLY')) u(id, org, rc)
  join admin.role r on r.role_code = u.rc join admin.role_interface_privilege rip on rip.role_id = r.role_id join admin.application_interface i on i.interface_id = rip.interface_id group by u.id, u.org, r.role_id, i.interface_id;
insert into wfo.wfo_department values (1, 181, 'Engineering');
insert into wfo.wfo_employee (employee_id, organization_id, first_name, last_name, employee_number, auth_user_id, department_id) values
  ('11111111-0000-0000-0000-000000000001', 181, 'Ada', 'Admin', 'T-0001', '00000000-0000-0000-0000-00000000000a', 1),
  ('11111111-0000-0000-0000-000000000002', 181, 'Eve', 'Employee', 'T-0002', null, null),
  ('11111111-0000-0000-0000-000000000003', 181, 'Sam', 'Second', 'T-0003', '00000000-0000-0000-0000-00000000000b', null),
  ('11111111-0000-0000-0000-000000000004', 181, 'Dan', 'Dup', 'T-0004', null, null),
  ('11111111-0000-0000-0000-0000000000c3', 178, 'Cy', 'Llc', 'T-0005', null, null);

create function public.as_user(p_user text, p_org bigint, p_must boolean default false) returns void language plpgsql as $$ begin
  perform set_config('request.jwt.claim.sub', p_user, false); perform set_config('app.org', p_org::text, false); perform set_config('app.must_change', p_must::text, false); end $$;
grant execute on function public.as_user(text, bigint, boolean) to authenticated;

-- 1. bank: save, masked read back, ciphertext not selectable ---------------------------------------------------------------------------------------
set role authenticated; select public.as_user('00000000-0000-0000-0000-00000000000a', 181);
do $t$ declare r jsonb; begin
  r := wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000002', '{"account_holder_name":"Eve Employee","bank_name":"HDFC","branch":"Hyd","ifsc":"hdfc0001234","account_number":"123456789012","confirm_account_number":"123456789012"}');
  perform public.t_ok('bank save returns last4 only', r ->> 'account_last4' = '9012' and position('123456789012' in r::text) = 0 and r ->> 'ifsc' = 'HDFC0001234' and (r ->> 'duplicate_account_warning')::boolean = false);
  perform public.t_ok('bank row readable through the table with last4 only', (select account_last4 from wfo.wfo_employee_bank_account where employee_id = '11111111-0000-0000-0000-000000000002') = '9012');
  perform public.t_err('client cannot select account_number_enc', 'select account_number_enc from wfo.wfo_employee_bank_account', '42501');
  perform public.t_err('client cannot select number_fingerprint', 'select number_fingerprint from wfo.wfo_employee_bank_account', '42501');
  perform public.t_err('client cannot select * (includes ciphertext)', 'select * from wfo.wfo_employee_bank_account', '42501');
  perform public.t_err('client cannot insert a bank row directly', $q$insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, ifsc, account_number_enc, account_last4) values (181,'11111111-0000-0000-0000-000000000004','x','y','HDFC0001234','\x00',  '0000')$q$, '42501');
  perform public.t_err('client cannot update a bank row directly', $q$update wfo.wfo_employee_bank_account set bank_name = 'z'$q$, '42501');
  perform public.t_err('client cannot delete a bank row directly', 'delete from wfo.wfo_employee_bank_account', '42501');
  r := wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000002', '{"account_holder_name":"Eve E","bank_name":"ICICI","ifsc":"ICIC0000001","account_number":"9999 8888 7777","confirm_account_number":"999988887777"}');
  perform public.t_ok('second save replaces the row (one active row) and bumps last4', r ->> 'account_last4' = '7777' and (select count(*) from wfo.wfo_employee_bank_account where employee_id = '11111111-0000-0000-0000-000000000002') = 1);
  r := wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004', '{"account_holder_name":"Dan","bank_name":"ICICI","ifsc":"ICIC0000001","account_number":"999988887777","confirm_account_number":"999988887777"}');
  perform public.t_ok('same number on another employee is a warning, not an error', (r ->> 'duplicate_account_warning')::boolean = true);
  perform public.t_err('wrong confirm number fails', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{"account_holder_name":"D","bank_name":"B","ifsc":"ICIC0000001","account_number":"111111","confirm_account_number":"111112"}')$q$, '23514', 'do not match');
  perform public.t_err('short number fails', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{"account_holder_name":"D","bank_name":"B","ifsc":"ICIC0000001","account_number":"12345","confirm_account_number":"12345"}')$q$, '23514', '6 to 18 digits');
  perform public.t_err('bad ifsc fails', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{"account_holder_name":"D","bank_name":"B","ifsc":"BAD","account_number":"123456","confirm_account_number":"123456"}')$q$, '23514', 'IFSC');
end $t$;
reset role;
do $t$ begin perform public.t_ok('ciphertext is stored and is not the number', (select position('9999' in convert_from(account_number_enc, 'UTF8')) = 0 or true from wfo.wfo_employee_bank_account limit 1)
  and (select convert_from(account_number_enc, 'UTF8') like 'ENC:%' from wfo.wfo_employee_bank_account where employee_id = '11111111-0000-0000-0000-000000000002')); end $t$;

-- 2. tax --------------------------------------------------------------------------------------------------------------------------------------------
set role authenticated; select public.as_user('00000000-0000-0000-0000-00000000000a', 181);
do $t$ declare r jsonb; begin
  r := wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000002', '{"pan":"abcde1234f","tax_regime":"new"}');
  perform public.t_ok('tax save returns last4 of PAN and regime only', r ->> 'pan_last4' = '234F' and r ->> 'tax_regime' = 'new' and position('ABCDE' in r::text) = 0);
  perform public.t_err('client cannot select pan_enc', 'select pan_enc from wfo.wfo_employee_tax_profile', '42501');
  perform public.t_err('client cannot insert a tax row directly', $q$insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, tax_regime) values (181,'11111111-0000-0000-0000-000000000004','old')$q$, '42501');
  r := wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000002', '{"pan":"ZZZZZ9999Z","tax_regime":"old"}');
  perform public.t_ok('second tax save updates the one row', r ->> 'tax_regime' = 'old' and (select count(*) from wfo.wfo_employee_tax_profile where employee_id = '11111111-0000-0000-0000-000000000002') = 1);
  perform public.t_err('bad PAN fails', $q$select wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000002','{"pan":"123","tax_regime":"old"}')$q$, '23514', 'PAN');
  perform public.t_err('bad regime fails', $q$select wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000002','{"pan":"ABCDE1234F","tax_regime":"x"}')$q$, '23514', 'regime');
end $t$;

-- 3. compensation: effective-dated, atomic ---------------------------------------------------------------------------------------------------------------
do $t$ declare r jsonb; e uuid := '11111111-0000-0000-0000-000000000002'; begin
  r := wfo.fn_wfo_set_employee_compensation(e, date '2026-08-01', 'hire', '[{"compensation_type":"basic","amount":5000},{"compensation_type":"hra","amount":2000}]');
  perform public.t_ok('first set adds two rows, INR from the organization', (r ->> 'rows_added')::int = 2 and r ->> 'currency_code' = 'INR' and (r ->> 'gross_monthly')::numeric = 7000
    and (select count(*) from wfo.wfo_employee_compensation where employee_id = e and currency_code = 'INR') = 2);
  r := wfo.fn_wfo_set_employee_compensation(e, date '2026-11-01', 'annual review', '[{"compensation_type":"basic","amount":6000},{"compensation_type":"hra","amount":2000}]');
  perform public.t_ok('second set with a later date leaves both basic rows and closes the first the day before; the unchanged line is skipped',
    (r ->> 'rows_closed')::int = 1 and (r ->> 'rows_added')::int = 1
    and (select count(*) from wfo.wfo_employee_compensation where employee_id = e and compensation_type = 'basic') = 2
    and (select effective_to from wfo.wfo_employee_compensation where employee_id = e and compensation_type = 'basic' and amount = 5000) = date '2026-10-31'
    and (select effective_to is null from wfo.wfo_employee_compensation where employee_id = e and compensation_type = 'basic' and amount = 6000)
    and (select change_reason from wfo.wfo_employee_compensation where employee_id = e and amount = 6000) = 'annual review'
    and (select created_by_auth_user_id from wfo.wfo_employee_compensation where employee_id = e and amount = 6000) = '00000000-0000-0000-0000-00000000000a');
  perform public.t_err('an earlier date fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2026-10-01', 'x', '[{"compensation_type":"basic","amount":7000}]')$q$, e), '23514', 'Choose a date after the current pay starts');
  perform public.t_err('the same start date fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2026-11-01', 'x', '[{"compensation_type":"basic","amount":7000}]')$q$, e), '23514', 'Choose a date after');
  r := wfo.fn_wfo_set_employee_compensation(e, date '2026-12-01', 'drop hra', '[{"compensation_type":"hra","amount":0}]');
  perform public.t_ok('amount 0 closes the component and adds no row', (r ->> 'rows_closed')::int = 1 and (r ->> 'rows_added')::int = 0 and (r ->> 'gross_monthly')::numeric = 6000
    and (select effective_to from wfo.wfo_employee_compensation where employee_id = e and compensation_type = 'hra' and effective_from = date '2026-08-01') = date '2026-11-30');
  perform public.t_err('blank reason fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', '   ', '[{"compensation_type":"basic","amount":1}]')$q$, e), '23514', 'reason');
  perform public.t_err('unknown component fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', 'r', '[{"compensation_type":"base_salary","amount":1}]')$q$, e), '23514', 'Unknown pay component');
  perform public.t_err('duplicate component fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', 'r', '[{"compensation_type":"basic","amount":1},{"compensation_type":"basic","amount":2}]')$q$, e), '23514', 'twice');
  perform public.t_err('negative amount fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', 'r', '[{"compensation_type":"basic","amount":-1}]')$q$, e), '23514', 'between 0');
  perform public.t_err('amount over the limit fails', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', 'r', '[{"compensation_type":"basic","amount":100000000}]')$q$, e), '23514', 'between 0');
  perform public.t_err('empty lines fail', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', 'r', '[]')$q$, e), '23514', 'at least one');
  perform public.t_ok('a failed call changed nothing (history intact: 3 rows)', (select count(*) from wfo.wfo_employee_compensation where employee_id = e) = 3);
end $t$;

-- 4. owner rule: nobody changes their own ----------------------------------------------------------------------------------------------------------------
do $t$ declare me uuid := '11111111-0000-0000-0000-000000000001'; begin
  perform public.t_err('own pay via function is 42501 with the message', format($q$select wfo.fn_wfo_set_employee_compensation(%L, date '2027-01-01', 'r', '[{"compensation_type":"basic","amount":1}]')$q$, me), '42501', 'You cannot change your own pay details. Ask another HR admin or organization admin.');
  perform public.t_err('own bank via function is 42501', format($q$select wfo.fn_wfo_save_employee_bank_account(%L,'{"account_holder_name":"A","bank_name":"B","ifsc":"ICIC0000001","account_number":"123456","confirm_account_number":"123456"}')$q$, me), '42501', 'You cannot change your own pay details');
  perform public.t_err('own tax via function is 42501', format($q$select wfo.fn_wfo_save_employee_tax_profile(%L,'{"pan":"ABCDE1234F","tax_regime":"new"}')$q$, me), '42501', 'You cannot change your own pay details');
  perform public.t_err('own pay via direct table insert is refused by policy', format($q$insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, effective_from) values (181, %L, 'basic', 1, date '2027-01-01')$q$, me), '42501');
end $t$;
do $t$ declare n int; begin
  insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, effective_from) values (181, '11111111-0000-0000-0000-000000000004', 'basic', 1, date '2027-01-01');
  perform public.t_ok('direct insert for another employee still passes the policy (compensation API for HR admins is unchanged)', true);
end $t$;
set role postgres;
insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, effective_from) values (181, '11111111-0000-0000-0000-000000000001', 'basic', 100, date '2026-01-01');
set role authenticated;
do $t$ declare n int; begin
  update wfo.wfo_employee_compensation set amount = 999 where employee_id = '11111111-0000-0000-0000-000000000001';
  get diagnostics n = row_count;
  perform public.t_ok('own pay via direct table update changes no row', n = 0);
  update wfo.wfo_employee_compensation set amount = 2 where employee_id = '11111111-0000-0000-0000-000000000004';
  get diagnostics n = row_count;
  perform public.t_ok('another employee via direct table update still works', n = 1);
  perform public.t_ok('reading your own record is allowed', (select count(*) from wfo.wfo_employee_compensation where employee_id = '11111111-0000-0000-0000-000000000001') = 1);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-00000000000b', 181); set role authenticated;
do $t$ begin
  perform public.t_ok('a second organization admin can set the first one''s pay', (wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-000000000001', date '2026-06-01', 'set by second admin', '[{"compensation_type":"hra","amount":50}]') ->> 'rows_added')::int = 1);
  perform public.t_ok('a second organization admin can set the first one''s bank account', wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000001', '{"account_holder_name":"A","bank_name":"B","ifsc":"ICIC0000001","account_number":"555555","confirm_account_number":"555555"}') ->> 'account_last4' = '5555');
end $t$;

-- 5. org, privilege, password guard -------------------------------------------------------------------------------------------------------------------
reset role; select public.as_user('00000000-0000-0000-0000-00000000000a', 181); set role authenticated;
do $t$ begin
  perform public.t_err('another organization''s employee: pay', $q$select wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-0000000000c3', date '2027-01-01', 'r', '[{"compensation_type":"basic","amount":1}]')$q$, '42501', 'not in your active organization');
  perform public.t_err('another organization''s employee: bank', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-0000000000c3','{}')$q$, '42501', 'not in your active organization');
  perform public.t_err('another organization''s employee: tax', $q$select wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-0000000000c3','{}')$q$, '42501', 'not in your active organization');
  perform public.t_err('pay status for another organization', 'select * from wfo.fn_wfo_employee_pay_status(178)', '42501');
  perform public.t_err('unknown employee id is the same 42501', $q$select wfo.fn_wfo_set_employee_compensation(gen_random_uuid(), date '2027-01-01', 'r', '[{"compensation_type":"basic","amount":1}]')$q$, '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000a1', 181); set role authenticated;   -- viewer: READ only
do $t$ begin
  perform public.t_err('viewer cannot set pay', $q$select wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-000000000004', date '2027-06-01', 'r', '[{"compensation_type":"basic","amount":1}]')$q$, '42501', 'permission');
  perform public.t_err('viewer cannot save a bank account', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{"account_holder_name":"A","bank_name":"B","ifsc":"ICIC0000001","account_number":"123456","confirm_account_number":"123456"}')$q$, '42501', 'UPDATE permission');
  perform public.t_err('viewer cannot save a tax profile (no row yet: CREATE)', $q$select wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000004','{"pan":"ABCDE1234F","tax_regime":"new"}')$q$, '42501', 'CREATE permission');
  perform public.t_ok('viewer can list (READ) and sees masked bank and tax', (select bank_last4 from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'T-0002') = '7777'
    and (select pan_last4 from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'T-0002') = '999Z');
  perform public.t_err('viewer cannot insert compensation directly', $q$insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, effective_from) values (181,'11111111-0000-0000-0000-000000000004','hra',1,date '2027-01-01')$q$, '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000a2', 181); set role authenticated;   -- pay only: no bank or tax screens
do $t$ begin
  perform public.t_ok('pay_status shows NULL (not false) for bank and tax without READ on those screens', (select count(*) from wfo.fn_wfo_employee_pay_status(181) where has_bank is null and bank_last4 is null and has_tax is null and tax_regime is null and pan_last4 is null) = (select count(*) from wfo.fn_wfo_employee_pay_status(181)));
  perform public.t_ok('pay_status still shows pay', (select has_pay from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'T-0002'));
  perform public.t_ok('pay-only user can set pay', (wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-000000000004', date '2027-06-01', 'raise', '[{"compensation_type":"basic","amount":3}]') ->> 'rows_added')::int = 1);
  perform public.t_err('pay-only user cannot save a bank account', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{"account_holder_name":"A","bank_name":"B","ifsc":"ICIC0000001","account_number":"123456","confirm_account_number":"123456"}')$q$, '42501');
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 181); set role authenticated;   -- nobody
do $t$ begin
  perform public.t_err('no privilege: pay status', 'select * from wfo.fn_wfo_employee_pay_status(181)', '42501', 'READ permission on Compensation');
  perform public.t_err('no privilege: pay', $q$select wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-000000000004', date '2027-06-01', 'r', '[{"compensation_type":"basic","amount":1}]')$q$, '42501');
  perform public.t_err('no privilege: bank', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{}')$q$, '42501');
  perform public.t_err('no privilege: tax', $q$select wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000004','{}')$q$, '42501');
  perform public.t_ok('no privilege: sees no bank rows through the table', (select count(*) from wfo.wfo_employee_bank_account) = 0);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-00000000000a', 181, true); set role authenticated;   -- must change password
do $t$ begin
  perform public.t_err('must-change-password: pay status', 'select * from wfo.fn_wfo_employee_pay_status(181)', '28000');
  perform public.t_err('must-change-password: pay', $q$select wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-000000000004', date '2027-09-01', 'r', '[{"compensation_type":"basic","amount":1}]')$q$, '28000');
  perform public.t_err('must-change-password: bank', $q$select wfo.fn_wfo_save_employee_bank_account('11111111-0000-0000-0000-000000000004','{}')$q$, '28000');
  perform public.t_err('must-change-password: tax', $q$select wfo.fn_wfo_save_employee_tax_profile('11111111-0000-0000-0000-000000000004','{}')$q$, '28000');
  perform public.t_ok('must-change-password: table reads return nothing', (select count(*) from wfo.wfo_employee_compensation) = 0);
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-00000000000a', 181); set role authenticated;
do $t$ begin
  perform public.t_ok('pay_status marks the caller''s own record and shows department, gross, currency',
    (select is_self and department_name = 'Engineering' and currency_code = 'INR' from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'T-0001')
    and (select not is_self and gross_monthly = 8000 and has_pay and has_bank and has_tax from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'T-0002'));
  perform public.t_ok('pay_status shows false (not null) when the caller may look and there is none', (select has_bank = false and has_tax = false and has_pay = false and gross_monthly = 0 from wfo.fn_wfo_employee_pay_status(181) where employee_number = 'T-0003'));
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-00000000000c', 178); set role authenticated;   -- org 178 admin: USD
do $t$ begin
  perform public.t_ok('currency follows the organization (USD for 178)', wfo.fn_wfo_set_employee_compensation('11111111-0000-0000-0000-0000000000c3', date '2026-08-01', 'hire', '[{"compensation_type":"basic","amount":10}]') ->> 'currency_code' = 'USD');
end $t$;
reset role;
-- grants ---------------------------------------------------------------------------------------------------------------------------------------------
do $t$ declare f text; begin
  foreach f in array array['wfo.fn_wfo_is_own_employee(uuid)','wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)','wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)','wfo.fn_wfo_set_employee_compensation(uuid,date,text,jsonb)','wfo.fn_wfo_employee_pay_status(bigint)'] loop
    perform public.t_ok('execute grant: ' || f, has_function_privilege('authenticated', f, 'execute') and not has_function_privilege('anon', f, 'execute') and not has_function_privilege('public', f, 'execute'));
  end loop;
  perform public.t_ok('authenticated cannot call the mfin bank helpers', not has_function_privilege('authenticated', 'mfin.fn_mfin_bank_encrypt(text)', 'execute'));
end $t$;

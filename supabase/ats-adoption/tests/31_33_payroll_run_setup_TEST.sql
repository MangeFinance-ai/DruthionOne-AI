-- LOCAL DATABASE ONLY. Setup + tests for file 31 (readiness) and the BEFORE half of file 33. Chain: runall (12..20b), people_stubs.sql, 27, this file, then 33, then 33_payroll_single_approver_TEST.sql.
create function public.t_ok(p_name text, p_cond boolean) returns void language plpgsql as $$ begin
  if p_cond is not true then raise exception 'FAIL: %', p_name; end if; raise notice 'PASS: %', p_name; end $$;
create function public.t_err(p_name text, p_sql text, p_state text, p_like text default null) returns void language plpgsql as $$
declare s text; m text; begin
  begin execute p_sql; exception when others then get stacked diagnostics s = returned_sqlstate, m = message_text;
    if s <> p_state or (p_like is not null and position(p_like in m) = 0) then raise exception 'FAIL: % (got % "%")', p_name, s, m; end if;
    raise notice 'PASS: %', p_name; return; end;
  raise exception 'FAIL: % (no error raised)', p_name; end $$;
create function public.as_user(p_user text, p_org bigint, p_must boolean default false) returns void language plpgsql as $$ begin
  perform set_config('request.jwt.claim.sub', p_user, false); perform set_config('app.org', p_org::text, false); perform set_config('app.must_change', p_must::text, false); end $$;
grant execute on function public.t_ok(text, boolean), public.t_err(text, text, text, text), public.as_user(text, bigint, boolean) to authenticated;
grant usage on schema public to authenticated;
create function admin.fn_session_account_usable() returns boolean language sql stable as $$ select true $$;   -- live: the Auth account is usable

-- roles: T_MFIN_READ (MFIN screens, READ only, no Workforce), T_PAYADMIN (all MFIN payroll privileges); ORG_ADMIN already exists in the stub (application ROOT)
insert into admin.role (role_code, role_name, application_id) values ('T_MFIN_READ', 'x', 4), ('T_PAYADMIN', 'x', 4);
insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
  select r.role_id, i.interface_id, p.privilege_id, 'ALLOW' from admin.role r cross join admin.application_interface i cross join admin.privilege p
  where i.interface_code = 'MFIN_MONTHLY_PAYROLL'
    and ((r.role_code = 'T_MFIN_READ' and p.privilege_code = 'READ') or (r.role_code = 'T_PAYADMIN' and p.privilege_code in ('CREATE','READ','UPDATE','DELETE','APPROVE','PUBLISH')));
-- users: M mfin-read only; G generator (pay admin); O org admin + pay admin; B second pay admin; N nobody
insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select u.id::uuid, u.org, r.role_id, i.interface_id from (values
    ('00000000-0000-0000-0000-0000000000e1', 181, 'T_MFIN_READ'), ('00000000-0000-0000-0000-0000000000e2', 181, 'T_PAYADMIN'),
    ('00000000-0000-0000-0000-0000000000e3', 181, 'T_PAYADMIN'), ('00000000-0000-0000-0000-0000000000e4', 181, 'T_PAYADMIN')) u(id, org, rc)
  join admin.role r on r.role_code = u.rc cross join admin.application_interface i where i.interface_code = 'MFIN_MONTHLY_PAYROLL';
insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select '00000000-0000-0000-0000-0000000000e3'::uuid, 181, r.role_id, i.interface_id from admin.role r cross join admin.application_interface i where r.role_code = 'ORG_ADMIN' and i.interface_code = 'USER_ROLES';

-- 1. readiness ---------------------------------------------------------------------------------------------------------------------------------------
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000e1', 181);
do $t$ declare r jsonb; n int; begin
  r := wfo.fn_payroll_readiness(181, date '2026-11-01');
  select count(*) into n from wfo.wfo_employee where organization_id = 181 and employment_status = 'active';
  perform public.t_ok('a user holding only MFIN READ gets the readiness (no Workforce privilege needed)', jsonb_array_length(r -> 'people') = n and r ->> 'currency_code' = 'INR' and r -> 'existing_run' = 'null'::jsonb);
  perform public.t_ok('readiness exposes no secret: no last4, no PAN, no bank name, no ciphertext keys', r::text !~* '(last4|pan|bank_name|account_number|_enc|ifsc|regime)');
  perform public.t_ok('a person with seeded pay is in the run; one without is skipped with the issue named',
    (select p ->> 'has_pay' from jsonb_array_elements(r -> 'people') p where p ->> 'employee_number' = 'EMP-000003') = 'true'
    and (select (p -> 'issues') @> '["No pay set"]' and p ->> 'will_be_in_run' = 'false' from jsonb_array_elements(r -> 'people') p where p ->> 'employee_number' = 'EMP-100001'));
  perform public.t_ok('missing bank and tax are listed as issues, not blockers', (select (p -> 'issues') @> '["No bank account","No tax profile"]' and p ->> 'will_be_in_run' = 'true' and p ->> 'ready' = 'false' from jsonb_array_elements(r -> 'people') p where p ->> 'employee_number' = 'EMP-000003'));
  perform public.t_err('another organization fails 42501', 'select wfo.fn_payroll_readiness(178, date ''2026-11-01'')', '42501', 'not in your active organization');
  perform public.t_err('a month that is not the first of the month fails 23514', 'select wfo.fn_payroll_readiness(181, date ''2026-11-15'')', '23514', 'first day');
  perform public.t_err('a null month fails 23514', 'select wfo.fn_payroll_readiness(181, null)', '23514');
end $t$;
reset role;
-- bank and tax present for EMP-000003 => ready
insert into wfo.wfo_employee_bank_account (organization_id, employee_id, account_holder_name, bank_name, ifsc, account_number_enc, account_last4) values (181, 'e0692de4-effe-4397-bbea-c5d3bfe9fe3a', 'U', 'B', 'HDFC0001234', '\x00', '0000');
insert into wfo.wfo_employee_tax_profile (organization_id, employee_id, tax_regime) values (181, 'e0692de4-effe-4397-bbea-c5d3bfe9fe3a', 'new');
set role authenticated; select public.as_user('00000000-0000-0000-0000-0000000000e1', 181);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_readiness(181, date '2026-11-01');
  perform public.t_ok('a person with pay, bank account and tax profile is ready, gross is the sum of the pay rows',
    (select p ->> 'ready' = 'true' and (p ->> 'gross_monthly')::numeric = 18000 and jsonb_array_length(p -> 'issues') = 0 from jsonb_array_elements(r -> 'people') p where p ->> 'employee_number' = 'EMP-000003'));
end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000ff', 181); set role authenticated;
do $t$ begin perform public.t_err('no MFIN payroll privilege fails 42501', 'select wfo.fn_payroll_readiness(181, date ''2026-11-01'')', '42501', 'READ permission on Payroll'); end $t$;
reset role; select public.as_user('00000000-0000-0000-0000-0000000000e1', 181, true); set role authenticated;
do $t$ begin perform public.t_err('a must-change-password session is refused 28000', 'select wfo.fn_payroll_readiness(181, date ''2026-11-01'')', '28000'); end $t$;
reset role;

-- 2. the approver rule BEFORE file 33 -------------------------------------------------------------------------------------------------------------------
select public.as_user('00000000-0000-0000-0000-0000000000e3', 181);
do $t$ declare r wfo.wfo_payroll_run; begin
  r := wfo.fn_wfo_generate_payroll_run(181, date '2026-12-01');
  perform public.t_ok('the organization admin generated a December draft', r.status = 'draft' and r.run_by_auth_user_id = '00000000-0000-0000-0000-0000000000e3');
  perform public.t_err('BEFORE file 33 even an organization admin is refused on their own run', format('select wfo.fn_wfo_approve_payroll_run(%L)', r.run_id), '42501', 'someone else must approve it');
end $t$;
select public.as_user('00000000-0000-0000-0000-0000000000e1', 181);
do $t$ declare r jsonb; begin
  r := wfo.fn_payroll_readiness(181, date '2026-12-01');
  perform public.t_ok('readiness reports the month''s existing draft run (run_id and status)', r -> 'existing_run' ->> 'status' = 'draft' and (r -> 'existing_run' ->> 'run_id') is not null);
end $t$;

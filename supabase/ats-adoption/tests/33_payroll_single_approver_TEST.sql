-- LOCAL DATABASE ONLY. The AFTER half of file 33: run after 31_33_payroll_run_setup_TEST.sql and 33_payroll_single_approver_PROPOSED.sql.
select public.as_user('00000000-0000-0000-0000-0000000000e3', 181);
do $t$ declare r wfo.wfo_payroll_run; v_dec uuid; begin
  select run_id into v_dec from wfo.wfo_payroll_run where organization_id = 181 and payroll_month = date '2026-12-01';
  r := wfo.fn_wfo_approve_payroll_run(v_dec);
  perform public.t_ok('AFTER file 33 an ORG_ADMIN approves their own run, the record shows the same person twice',
    r.status = 'processing' and r.run_by_auth_user_id = r.approved_by_auth_user_id and r.approved_by_auth_user_id = '00000000-0000-0000-0000-0000000000e3');
  perform public.t_ok('every draft payslip of that run became approved', not exists (select 1 from wfo.wfo_payslip where run_id = v_dec and status <> 'approved') and exists (select 1 from wfo.wfo_payslip where run_id = v_dec));
end $t$;
-- a non-admin generator is still refused
select public.as_user('00000000-0000-0000-0000-0000000000e2', 181);
do $t$ declare r wfo.wfo_payroll_run; begin
  r := wfo.fn_wfo_generate_payroll_run(181, date '2027-01-01');
  perform public.t_err('a non-admin generator is STILL refused on their own run', format('select wfo.fn_wfo_approve_payroll_run(%L)', r.run_id), '42501', 'You generated this run, so someone else must approve it.');
end $t$;
-- a non-generator approves as before
select public.as_user('00000000-0000-0000-0000-0000000000e4', 181);
do $t$ declare r wfo.wfo_payroll_run; v uuid; begin
  select run_id into v from wfo.wfo_payroll_run where organization_id = 181 and payroll_month = date '2027-01-01';
  r := wfo.fn_wfo_approve_payroll_run(v);
  perform public.t_ok('a non-generator approves as before; approver differs from generator', r.status = 'processing' and r.approved_by_auth_user_id <> r.run_by_auth_user_id);
  perform public.t_err('a second approval of the same run is refused (23514: not a draft)', format('select wfo.fn_wfo_approve_payroll_run(%L)', r.run_id), '23514', 'cannot be approved');
end $t$;
-- the privilege is still required
select public.as_user('00000000-0000-0000-0000-0000000000e1', 181);
do $t$ declare v uuid; begin
  select run_id into v from wfo.wfo_payroll_run where organization_id = 181 and payroll_month = date '2026-12-01';
  perform public.t_err('a user without APPROVE is refused', format('select wfo.fn_wfo_approve_payroll_run(%L)', v), '42501', 'APPROVE permission');
end $t$;
-- an ORG_ADMIN of ANOTHER organization is not an exception in this one
insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select '00000000-0000-0000-0000-0000000000e5'::uuid, 178, r.role_id, i.interface_id from admin.role r cross join admin.application_interface i where r.role_code = 'ORG_ADMIN' and i.interface_code = 'USER_ROLES';
insert into admin.user_role (auth_user_id, organization_id, role_id, interface_id)
  select '00000000-0000-0000-0000-0000000000e5'::uuid, 181, r.role_id, i.interface_id from admin.role r cross join admin.application_interface i where r.role_code = 'T_PAYADMIN' and i.interface_code = 'MFIN_MONTHLY_PAYROLL';
select public.as_user('00000000-0000-0000-0000-0000000000e5', 181);
do $t$ declare r wfo.wfo_payroll_run; begin
  r := wfo.fn_wfo_generate_payroll_run(181, date '2027-02-01');
  perform public.t_err('an ORG_ADMIN of another organization only is still refused on their own run here', format('select wfo.fn_wfo_approve_payroll_run(%L)', r.run_id), '42501', 'someone else must approve it');
end $t$;

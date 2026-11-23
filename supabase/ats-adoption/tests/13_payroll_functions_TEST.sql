-- LOCAL DATABASE ONLY. Executed on a throwaway PostgreSQL 18 with tests/local_stubs.sql, local_fixtures.sql and local_users.sql
-- (a stand-in schema, not the live one). Never run against the live project. Fixtures it needs:
--   org 181 (INR) and org 999 (other org); users ua and ub (both PAYROLL_ADMIN, org 181), ub2 (ORG_ADMIN without payroll), uc (user in org 999);
--   PAYROLL_ADMIN holds the eight privileges on MFIN_MONTHLY_PAYROLL; ORG_ADMIN holds none;
--   11 active employees in org 181; compensation per docs/PAYROLL-BUILD-BRIEF.md section 6 (Udaya, Poorna);
--   config rows: pt (slab), tds (percentage_of_gross 18, deduction); an employer-borne config row is added in test 12.
-- Each test prints one 'PASS name' / 'FAIL name' notice and raises at the end if any failed.
-- Helper: act_as(user uuid, org bigint) must set auth.uid() and the caller's active organization the way the local
-- stubs of admin.fn_caller_organization_id() read them.

do $t$
declare
  v_fail int := 0; v_run wfo.wfo_payroll_run; v_udaya uuid; v_poorna uuid; v_slip wfo.wfo_payslip; v_snap jsonb; v_line uuid; v_msg text;
  r record;
  function_names text[] := array['fn_wfo_generate_payroll_run','fn_wfo_cancel_payroll_run','fn_wfo_payroll_runs','fn_wfo_payroll_run_detail',
    'fn_wfo_payslip_detail','fn_wfo_set_payslip_line','fn_wfo_add_payslip_line','fn_wfo_remove_payslip_line',
    'fn_wfo_approve_payslip','fn_wfo_publish_payslip','fn_wfo_approve_payroll_run','fn_wfo_publish_payroll_run'];
begin
  select employee_id into v_udaya from wfo.wfo_employee where employee_number = 'EMP-000003' and organization_id = 181;
  select employee_id into v_poorna from wfo.wfo_employee where employee_number = 'EMP-000006' and organization_id = 181;

  -- 1. generate as :ua
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true); perform set_config('app.org', '181', true);
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2026-10-01');
  if v_run.employee_count = 2 and v_run.total_gross = 28000 and v_run.total_deductions = 5040 and v_run.total_net = 22960 then raise notice 'PASS 1 generate: 2 payslips, 28000/5040/22960';
  else v_fail := v_fail + 1; raise notice 'FAIL 1 generate: %', to_jsonb(v_run); end if;

  -- 2. Udaya
  select * into v_slip from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  if v_slip.gross_pay = 18000 and v_slip.total_deductions = 3240 and v_slip.net_pay = 14760
     and (select count(*) from wfo.wfo_payslip_earning where payslip_id = v_slip.payslip_id) = 4
     and exists (select 1 from wfo.wfo_payslip_earning where payslip_id = v_slip.payslip_id and component_label = 'Wellbeing Subsidy' and earning_type = 'allowance')
  then raise notice 'PASS 2 Udaya 18000/3240/14760 with Wellbeing Subsidy as one of four earnings';
  else v_fail := v_fail + 1; raise notice 'FAIL 2 Udaya %', to_jsonb(v_slip); end if;

  -- 3. Poorna
  select * into v_slip from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_poorna;
  if v_slip.gross_pay = 10000 and v_slip.total_deductions = 1800 and v_slip.net_pay = 8200 then raise notice 'PASS 3 Poorna 10000/1800/8200';
  else v_fail := v_fail + 1; raise notice 'FAIL 3 Poorna %', to_jsonb(v_slip); end if;

  -- 4. second generate refused
  begin perform wfo.fn_wfo_generate_payroll_run(181, date '2026-10-01'); v_fail := v_fail + 1; raise notice 'FAIL 4 duplicate run allowed';
  exception when unique_violation then raise notice 'PASS 4 second generate refused'; end;

  -- 5. skip count in notes
  if (select notes from wfo.wfo_payroll_run where run_id = v_run.run_id) = '2 payslips generated, 9 employees skipped (no compensation)'
  then raise notice 'PASS 5 notes'; else v_fail := v_fail + 1; raise notice 'FAIL 5 notes: %', (select notes from wfo.wfo_payroll_run where run_id = v_run.run_id); end if;

  -- 6. set line recalculates percentage deductions
  select earning_id into v_line from wfo.wfo_payslip_earning e join wfo.wfo_payslip p using (payslip_id)
   where p.run_id = v_run.run_id and p.employee_id = v_udaya and e.component_label = 'Transport Allowance';
  perform wfo.fn_wfo_set_payslip_line('earning', v_line, 6500);
  select * into v_slip from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  if v_slip.gross_pay = 18500 and v_slip.total_deductions = 3330 and v_slip.net_pay = 15170 then raise notice 'PASS 6 edit 6500 -> 18500/3330/15170';
  else v_fail := v_fail + 1; raise notice 'FAIL 6 edit %', to_jsonb(v_slip); end if;
  perform wfo.fn_wfo_set_payslip_line('earning', v_line, 6000);

  -- 7. the creator cannot approve
  begin perform wfo.fn_wfo_approve_payroll_run(v_run.run_id); v_fail := v_fail + 1; raise notice 'FAIL 7 creator approved';
  exception when insufficient_privilege then raise notice 'PASS 7 creator cannot approve'; end;

  -- 8. publish before approve refused
  begin perform wfo.fn_wfo_publish_payslip((select payslip_id from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya));
    v_fail := v_fail + 1; raise notice 'FAIL 8 published a draft';
  exception when check_violation then raise notice 'PASS 8 publish before approve refused'; end;

  -- 9. another user approves; run becomes processing
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b1', true); perform set_config('app.org', '181', true);
  perform wfo.fn_wfo_approve_payroll_run(v_run.run_id);
  if (select status from wfo.wfo_payroll_run where run_id = v_run.run_id) = 'processing' then raise notice 'PASS 9 other user approved, run processing';
  else v_fail := v_fail + 1; raise notice 'FAIL 9 status'; end if;

  -- 10. edit after approve refused
  begin perform wfo.fn_wfo_set_payslip_line('earning', v_line, 7000); v_fail := v_fail + 1; raise notice 'FAIL 10 edit after approve allowed';
  exception when check_violation then raise notice 'PASS 10 edit after approve refused'; end;

  -- 11. publish run and check the snapshot
  perform wfo.fn_wfo_publish_payroll_run(v_run.run_id);
  select snapshot_json into v_snap from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  if (select status from wfo.wfo_payroll_run where run_id = v_run.run_id) = 'processed'
     and v_snap ?& array['version','employee','organization_name','period','currency','paid_days','lop_days','earnings','deductions','totals','remarks','published_at','published_by']
     and not (v_snap ?| array['issuer','address','logo','footer','registration'])
     and (v_snap->>'paid_days')::int = 31 and (v_snap->>'lop_days')::int = 0
  then raise notice 'PASS 11 publish: processed, snapshot complete, no header'; else v_fail := v_fail + 1; raise notice 'FAIL 11 snapshot %', v_snap; end if;

  -- 12. cancel only when all draft (a published run cannot be cancelled)
  begin perform wfo.fn_wfo_cancel_payroll_run(v_run.run_id); v_fail := v_fail + 1; raise notice 'FAIL 12 cancelled a processed run';
  exception when check_violation then raise notice 'PASS 12 cancel refused when not draft'; end;

  -- 13. anon / PUBLIC cannot execute
  for r in select p.proname from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = any(function_names)
           and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('public', p.oid, 'execute')) loop
    v_fail := v_fail + 1; raise notice 'FAIL 13 % executable by anon/PUBLIC', r.proname;
  end loop;
  raise notice 'PASS 13 anon/PUBLIC check done';

  -- 14. caller from another organization is refused
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000c1', true); perform set_config('app.org', '999', true);
  begin perform wfo.fn_wfo_payroll_runs(181); v_fail := v_fail + 1; raise notice 'FAIL 14 other org read runs';
  exception when insufficient_privilege then raise notice 'PASS 14 other organization refused'; end;

  -- 15. cancel works while every payslip is draft; the month can then be generated again
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000a1', true); perform set_config('app.org', '181', true);
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2026-11-01');
  v_run := wfo.fn_wfo_cancel_payroll_run(v_run.run_id);
  if v_run.status = 'cancelled' and (select count(*) from wfo.wfo_payslip where run_id = v_run.run_id) = 0 then raise notice 'PASS 15 cancel of an all-draft run removes its payslips';
  else v_fail := v_fail + 1; raise notice 'FAIL 15 cancel %', to_jsonb(v_run); end if;
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2026-11-01');
  v_run := wfo.fn_wfo_cancel_payroll_run(v_run.run_id);
  raise notice 'PASS 15b regenerate after cancel';

  -- 16. an employer-borne deduction prints but never reduces net
  insert into wfo.wfo_payroll_component_config (organization_id, component_category, component_type, component_label, calculation_method, percentage, borne_by, effective_from, is_active, display_order)
    values (181, 'deduction', 'pf_employer', 'PF Employer', 'percentage_of_basic', 12, 'employer', date '2026-04-01', true, 9);
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2026-12-01');
  select * into v_slip from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  if v_slip.gross_pay = 18000 and v_slip.total_deductions = 3240 and v_slip.net_pay = 14760
     and exists (select 1 from wfo.wfo_payslip_deduction where payslip_id = v_slip.payslip_id and borne_by = 'employer' and amount = 600)
  then raise notice 'PASS 16 employer-borne PF 600 printed, net unchanged at 14760';
  else v_fail := v_fail + 1; raise notice 'FAIL 16 employer-borne %', to_jsonb(v_slip); end if;
  perform wfo.fn_wfo_cancel_payroll_run(v_run.run_id);
  delete from wfo.wfo_payroll_component_config where component_label = 'PF Employer';

  -- 17. add and remove a manual line; only manual lines can be removed
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2027-01-01');
  select payslip_id into v_line from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  perform wfo.fn_wfo_add_payslip_line(v_line, 'earning', 'bonus', '  Spot bonus  ', 1000);
  select * into v_slip from wfo.wfo_payslip where payslip_id = v_line;
  if v_slip.gross_pay = 19000 and v_slip.total_deductions = 3420 and v_slip.net_pay = 15580
     and exists (select 1 from wfo.wfo_payslip_earning where payslip_id = v_line and component_label = 'Spot bonus' and source = 'manual')
  then raise notice 'PASS 17 manual bonus 1000: 19000/3420/15580 (TDS follows gross)'; else v_fail := v_fail + 1; raise notice 'FAIL 17 add %', to_jsonb(v_slip); end if;
  begin perform wfo.fn_wfo_remove_payslip_line('earning', (select earning_id from wfo.wfo_payslip_earning where payslip_id = v_line and component_label = 'Basic Salary'));
    v_fail := v_fail + 1; raise notice 'FAIL 17b removed an auto line';
  exception when check_violation then raise notice 'PASS 17b auto line cannot be removed'; end;
  perform wfo.fn_wfo_remove_payslip_line('earning', (select earning_id from wfo.wfo_payslip_earning where payslip_id = v_line and component_label = 'Spot bonus'));
  select * into v_slip from wfo.wfo_payslip where payslip_id = v_line;
  if v_slip.gross_pay = 18000 and v_slip.net_pay = 14760 then raise notice 'PASS 17c manual line removed, totals restored'; else v_fail := v_fail + 1; raise notice 'FAIL 17c %', to_jsonb(v_slip); end if;
  perform wfo.fn_wfo_cancel_payroll_run(v_run.run_id);

  -- 18. a zero compensation row makes no earning line, and the snapshot carries each line's source
  insert into wfo.wfo_employee_compensation (organization_id, employee_id, compensation_type, amount, currency_code, effective_from, change_reason, status)
    values (181, v_udaya, 'bonus', 0, 'INR', date '2026-04-01', 'zero-bonus test', true);
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2027-02-01');
  select * into v_slip from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  if (select count(*) from wfo.wfo_payslip_earning where payslip_id = v_slip.payslip_id) = 4 and v_slip.gross_pay = 18000
     and not exists (select 1 from wfo.wfo_payslip_earning where payslip_id = v_slip.payslip_id and component_label = 'Bonus')
  then raise notice 'PASS 18 zero Bonus row made no line: 4 earnings, gross 18000'; else v_fail := v_fail + 1; raise notice 'FAIL 18 %', to_jsonb(v_slip); end if;
  perform wfo.fn_wfo_cancel_payroll_run(v_run.run_id);
  delete from wfo.wfo_employee_compensation where change_reason = 'zero-bonus test';
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b1', true);
  if (select bool_and(l ? 'source') from wfo.wfo_payslip p, jsonb_array_elements(p.snapshot_json->'earnings') l
       where p.run_id = (select run_id from wfo.wfo_payroll_run where payroll_month = date '2026-10-01' and status <> 'cancelled')) is true
  then raise notice 'PASS 18b snapshot earning lines carry source'; else v_fail := v_fail + 1; raise notice 'FAIL 18b'; end if;

  -- 19. ORG_ADMIN holds no payroll: an ORG_ADMIN-only person is refused, and the live grant rule refuses to give ORG_ADMIN any MFIN screen
  perform set_config('request.jwt.claim.sub', '00000000-0000-0000-0000-0000000000b2', true); perform set_config('app.org', '181', true);
  begin perform wfo.fn_wfo_payroll_runs(181); v_fail := v_fail + 1; raise notice 'FAIL 19 ORG_ADMIN read payroll';
  exception when insufficient_privilege then raise notice 'PASS 19 an ORG_ADMIN-only person is refused payroll'; end;
  begin
    insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect, status)
      select ro.role_id, i.interface_id, p.privilege_id, 'ALLOW', true from admin.role ro, admin.application_interface i, admin.privilege p
       where ro.role_code = 'ORG_ADMIN' and i.interface_code = 'MFIN_MONTHLY_PAYROLL' and p.privilege_code = 'READ';
    v_fail := v_fail + 1; raise notice 'FAIL 19b ORG_ADMIN payroll grant accepted';
  exception when check_violation then raise notice 'PASS 19b the live validator refuses an MFIN grant to ORG_ADMIN (application 2)'; end;

  if v_fail > 0 then raise exception '% payroll function test(s) failed', v_fail; end if;
end $t$;

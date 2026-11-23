-- LOCAL ONLY (see 13_payroll_functions_TEST.sql). Run after files 12-20 with local_users.sql applied.
do $t$
declare
  v_fail int := 0; v_run wfo.wfo_payroll_run; v_udaya uuid := 'e0692de4-effe-4397-bbea-c5d3bfe9fe3a'; v_poorna uuid := '6d12dc05-7295-43fa-85e5-f20f5afa51e8';
  v_slip uuid; v_slip_poorna uuid; v_tpl uuid; v_doc jsonb; v_n int; v_logs int; v_rows jsonb;
  v_read_only_role bigint; v_pay_read_role bigint;
  ua text := '00000000-0000-0000-0000-0000000000a1'; ub text := '00000000-0000-0000-0000-0000000000b1'; uc text := '00000000-0000-0000-0000-0000000000c1';
  d1 text := '00000000-0000-0000-0000-0000000000d1'; d2 text := '00000000-0000-0000-0000-0000000000d2';
  f1 text := '00000000-0000-0000-0000-0000000000f1'; g1 text := '00000000-0000-0000-0000-0000000000g1';
begin
  g1 := '00000000-0000-0000-0000-0000000000a9';
  -- roles for the READ-only cases
  insert into admin.role (role_code, role_name, application_id) values ('EMP_READ_ONLY', 'x', 5) returning role_id into v_read_only_role;
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
    select v_read_only_role, i.interface_id, p.privilege_id, 'ALLOW' from admin.application_interface i, admin.privilege p where i.interface_code = 'WFO_MY_PAYSLIPS' and p.privilege_code = 'READ';
  insert into admin.role (role_code, role_name, application_id) values ('PAY_READ_ONLY', 'x', 4) returning role_id into v_pay_read_role;
  insert into admin.role_interface_privilege (role_id, interface_id, privilege_id, effect)
    select v_pay_read_role, i.interface_id, p.privilege_id, 'ALLOW' from admin.application_interface i, admin.privilege p where i.interface_code = 'MFIN_MONTHLY_PAYROLL' and p.privilege_code = 'READ';
  insert into admin.user_role (auth_user_id, organization_id, role_id) values (f1::uuid, 181, v_read_only_role), (g1::uuid, 181, v_pay_read_role);
  update wfo.wfo_employee set auth_user_id = f1::uuid where employee_id = v_poorna;   -- Poorna's login is the READ-only one

  -- generate as A, approve and publish as B
  perform set_config('app.org', '181', true); perform set_config('request.jwt.claim.sub', ua, true);
  v_run := wfo.fn_wfo_generate_payroll_run(181, date '2026-10-01');
  select payslip_id into v_slip from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_udaya;
  select payslip_id into v_slip_poorna from wfo.wfo_payslip where run_id = v_run.run_id and employee_id = v_poorna;

  -- 1. a draft payslip is refused
  perform set_config('request.jwt.claim.sub', d1, true);
  begin perform wfo.fn_payslip_document(v_slip, false); v_fail := v_fail + 1; raise notice 'FAIL 1 draft readable';
  exception when check_violation then raise notice 'PASS 1 draft payslip refused'; end;

  perform set_config('request.jwt.claim.sub', ub, true);
  perform wfo.fn_wfo_approve_payroll_run(v_run.run_id);
  perform wfo.fn_wfo_publish_payroll_run(v_run.run_id);

  -- 2. the owner views and downloads; a view logs nothing, a download logs one row with the template id
  perform set_config('request.jwt.claim.sub', d1, true);
  v_doc := wfo.fn_payslip_document(v_slip, false);
  select count(*) into v_logs from wfo.wfo_payroll_download_log;
  select id into v_tpl from mfin.invoice_template where template_code = 'PAYSLIP_IN';
  if v_doc->>'access' = 'employee' and v_logs = 0 and (v_doc->'template'->>'id')::uuid = v_tpl and v_doc->'template'->>'variant' = 'IN'
  then raise notice 'PASS 2 owner views; no log row; default template used when none given'; else v_fail := v_fail + 1; raise notice 'FAIL 2 %', v_doc; end if;
  v_doc := wfo.fn_payslip_document(v_slip, true, v_tpl);
  if (select count(*) from wfo.wfo_payroll_download_log where kind = 'payslip_pdf' and template_id = v_tpl and payslip_id = v_slip and actor_auth_user_id = d1::uuid) = 1
  then raise notice 'PASS 3 download logs one row carrying the template id'; else v_fail := v_fail + 1; raise notice 'FAIL 3 log'; end if;

  -- 3. year to date
  if (v_doc->'ytd'->>'label') = 'FY 2026-27' and (v_doc->'ytd'->>'payslip_count')::int = 1 and (v_doc->'ytd'->>'gross')::numeric = 18000
     and (v_doc->'ytd'->>'deductions')::numeric = 3240 and (v_doc->'ytd'->>'tds')::numeric = 3240 and (v_doc->'ytd'->>'net')::numeric = 14760
  then raise notice 'PASS 4 year to date 18000 / 3240 / TDS 3240 / 14760, count 1'; else v_fail := v_fail + 1; raise notice 'FAIL 4 %', v_doc->'ytd'; end if;

  -- 4. another employee cannot read Udaya's payslip
  perform set_config('request.jwt.claim.sub', d2, true);
  begin perform wfo.fn_payslip_document(v_slip, false); v_fail := v_fail + 1; raise notice 'FAIL 5 another employee read it';
  exception when insufficient_privilege then raise notice 'PASS 5 another employee refused'; end;

  -- 5. an employee with only READ can view but p_download true is refused
  perform set_config('request.jwt.claim.sub', f1, true);
  perform wfo.fn_payslip_document(v_slip_poorna, false);
  begin perform wfo.fn_payslip_document(v_slip_poorna, true); v_fail := v_fail + 1; raise notice 'FAIL 6 READ-only downloaded';
  exception when insufficient_privilege then raise notice 'PASS 6 READ-only employee views, download refused'; end;

  -- 6. a payroll user with DOWNLOAD can; with READ only can view but not download
  perform set_config('request.jwt.claim.sub', ua, true);
  v_doc := wfo.fn_payslip_document(v_slip, true);
  if v_doc->>'access' = 'payroll' then raise notice 'PASS 7 payroll user with DOWNLOAD downloads'; else v_fail := v_fail + 1; raise notice 'FAIL 7'; end if;
  perform set_config('request.jwt.claim.sub', g1, true);
  perform wfo.fn_payslip_document(v_slip, false);
  begin perform wfo.fn_payslip_document(v_slip, true); v_fail := v_fail + 1; raise notice 'FAIL 8 READ-only payroll user downloaded';
  exception when insufficient_privilege then raise notice 'PASS 8 READ-only payroll user views, download refused'; end;

  -- 7. template validation
  perform set_config('request.jwt.claim.sub', ua, true);
  begin perform wfo.fn_payslip_document(v_slip, false, gen_random_uuid()); v_fail := v_fail + 1; raise notice 'FAIL 9 unknown template accepted';
  exception when check_violation then raise notice 'PASS 9 unknown template id refused'; end;
  begin perform wfo.fn_payslip_document(v_slip, false, '02a60aa9-ad62-4037-a562-02378a46340d'); v_fail := v_fail + 1; raise notice 'FAIL 10 INVOICE template accepted';
  exception when check_violation then raise notice 'PASS 10 an INVOICE template id is refused'; end;
  if jsonb_array_length(wfo.fn_payslip_templates(v_slip)) = 1 and wfo.fn_payslip_templates(v_slip)->0->>'code' = 'PAYSLIP_IN'
  then raise notice 'PASS 11 template list holds the one PAYROLL template'; else v_fail := v_fail + 1; raise notice 'FAIL 11 %', wfo.fn_payslip_templates(v_slip); end if;

  -- 8. another organization is refused
  perform set_config('app.org', '999', true); perform set_config('request.jwt.claim.sub', uc, true);
  begin perform wfo.fn_payslip_document(v_slip, false); v_fail := v_fail + 1; raise notice 'FAIL 12 other org read';
  exception when insufficient_privilege then raise notice 'PASS 12 another organization refused'; end;
  perform set_config('app.org', '181', true);

  -- 9. register: needs EXPORT; two rows, 14760 and 8200, logged once
  perform set_config('request.jwt.claim.sub', g1, true);
  begin perform wfo.fn_payroll_register(v_run.run_id); v_fail := v_fail + 1; raise notice 'FAIL 13 register without EXPORT';
  exception when insufficient_privilege then raise notice 'PASS 13 register refused without EXPORT'; end;
  perform set_config('request.jwt.claim.sub', ua, true);
  v_rows := wfo.fn_payroll_register(v_run.run_id);
  if jsonb_array_length(v_rows) = 2 and (v_rows->0->>'net_pay')::numeric + (v_rows->1->>'net_pay')::numeric = 22960
     and (select count(*) from wfo.wfo_payroll_download_log where kind = 'register_csv') = 1
  then raise notice 'PASS 14 register: 2 rows (%/%), 1 log row', v_rows->0->>'net_pay', v_rows->1->>'net_pay'; else v_fail := v_fail + 1; raise notice 'FAIL 14 %', v_rows; end if;

  -- 10. anon / PUBLIC cannot execute
  select count(*) into v_n from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_payslip_access','fn_payslip_templates','fn_payslip_document','fn_payroll_register')
    and (has_function_privilege('anon', p.oid, 'execute') or has_function_privilege('public', p.oid, 'execute'));
  if v_n = 0 then raise notice 'PASS 15 anon/PUBLIC cannot execute any download function'; else v_fail := v_fail + 1; raise notice 'FAIL 15 % executable', v_n; end if;
  if has_table_privilege('authenticated', 'wfo.wfo_payroll_download_log', 'select') then v_fail := v_fail + 1; raise notice 'FAIL 16 log readable'; else raise notice 'PASS 16 download log has no direct grant'; end if;

  if v_fail > 0 then raise exception '% download test(s) failed', v_fail; end if;
end $t$;

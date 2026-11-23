-- LOCAL ONLY (see 13_payroll_functions_TEST.sql). Run after files 18 and 19. Covers the table rules of file 18; the two patched readers
-- touch many tables that the local stub does not model, so they are verified by 18_invoice_template_type_VERIFY.sql on live and by the
-- md5 round trip of the text replacement instead (documented in 18_invoice_readers_AUDIT.md).
do $t$
declare
  v_fail int := 0; v_le uuid := '637b7c29-c58e-4e46-b433-46f1be77ba14'; v_def text;
begin
  if (select count(*) from mfin.invoice_template where legal_entity_id = v_le and is_default and status = 'ACTIVE') = 2
  then raise notice 'PASS 1 a PAYROLL default and an INVOICE default coexist for one legal entity'; else v_fail := v_fail + 1; raise notice 'FAIL 1'; end if;

  begin insert into mfin.invoice_template (organization_id, legal_entity_id, template_code, template_name, layout_code, is_default) values (181, v_le, 'C2', 'Second', 'CLASSIC', true);
    v_fail := v_fail + 1; raise notice 'FAIL 2 second INVOICE default allowed';
  exception when unique_violation then raise notice 'PASS 2 second INVOICE default refused'; end;

  begin insert into mfin.invoice_template (organization_id, legal_entity_id, template_code, template_name, template_type, layout_code, is_default) values (181, v_le, 'P2', 'Second payslip', 'PAYROLL', 'PAYSLIP', true);
    v_fail := v_fail + 1; raise notice 'FAIL 3 second PAYROLL default allowed';
  exception when unique_violation then raise notice 'PASS 3 second PAYROLL default refused'; end;

  begin insert into mfin.invoice_template (organization_id, legal_entity_id, template_code, template_name, template_type, layout_code) values (181, v_le, 'P3', 'Bad', 'PAYROLL', 'CLASSIC');
    v_fail := v_fail + 1; raise notice 'FAIL 4 PAYROLL with CLASSIC allowed';
  exception when check_violation then raise notice 'PASS 4 PAYROLL row with layout CLASSIC refused'; end;

  begin insert into mfin.invoice_template (organization_id, legal_entity_id, template_code, template_name, template_type, layout_code) values (181, v_le, 'I3', 'Bad', 'INVOICE', 'PAYSLIP');
    v_fail := v_fail + 1; raise notice 'FAIL 5 INVOICE with PAYSLIP allowed';
  exception when check_violation then raise notice 'PASS 5 INVOICE row with layout PAYSLIP refused'; end;

  if (select template_type from mfin.invoice_template where id = '02a60aa9-ad62-4037-a562-02378a46340d') = 'INVOICE'
  then raise notice 'PASS 6 the existing CLASSIC row stayed INVOICE'; else v_fail := v_fail + 1; raise notice 'FAIL 6'; end if;

  v_def := pg_get_functiondef('mfin.fn_mfin_build_ar_invoice_render_model(uuid,uuid,jsonb)'::regprocedure);
  if v_def like '%t.template_type = ''INVOICE''%' and pg_get_functiondef('mfin.fn_mfin_save_recurring_invoice_schedule(jsonb)'::regprocedure) like '%t.template_type = ''INVOICE''%'
     and pg_get_functiondef('mfin.fn_mfin_rip_generate(date,bigint,uuid)'::regprocedure) not like '%template_type%'
  then raise notice 'PASS 7 both readers filter on INVOICE; rip_generate unchanged'; else v_fail := v_fail + 1; raise notice 'FAIL 7 readers'; end if;

  if v_fail > 0 then raise exception '% template test(s) failed', v_fail; end if;
end $t$;

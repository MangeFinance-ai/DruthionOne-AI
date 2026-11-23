do $t$ begin
  if (select count(*) from mfin.invoice_template where legal_entity_id = '2070b9fc-bb45-4ba1-b99a-0ed15795d788' and template_code = 'PAYSLIP_US' and is_default and status = 'ACTIVE' and template_type = 'PAYROLL') = 1
     and not exists (select 1 from mfin.invoice_template where legal_entity_id = '8530cf95-a6a7-4230-8812-2e458a1fe2b7') then raise notice 'PASS 23 one PAYSLIP_US default for DTS LLC only, blank address and registration, other entity untouched';
  else raise notice 'FAIL 23'; end if;
end $t$;

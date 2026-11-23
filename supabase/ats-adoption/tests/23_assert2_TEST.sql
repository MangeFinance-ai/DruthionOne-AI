do $t$ begin
  if not exists (select 1 from mfin.invoice_template where template_code = 'PAYSLIP_US') and not exists (select 1 from supabase_migrations.schema_migrations where version = '20261031130000')
     and (select count(*) from mfin.invoice_template where organization_id = 181) = 2 then raise notice 'PASS 23 rollback removes only PAYSLIP_US';
  else raise notice 'FAIL 23 rollback'; end if;
end $t$;

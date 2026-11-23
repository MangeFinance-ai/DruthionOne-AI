-- Rollback for file 38: drops the statutory functions and tables and the ledger row. Run file 39's rollback FIRST (it removes the cascade lines that name these tables).
-- REFUSES while any authority, payment or filing exists: those are the organization's own tax records, so archive them and delete them deliberately first.
begin;
do $guard$
begin
  if position('wfo_payroll_authority' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0 then
    raise exception 'PAYROLL_STATUTORY_ROLLBACK_BLOCKED: file 39 is still applied (the organization cascade names these tables). Roll file 39 back first.';
  end if;
  if exists (select 1 from wfo.wfo_payroll_authority) or exists (select 1 from wfo.wfo_payroll_statutory_payment) or exists (select 1 from wfo.wfo_payroll_statutory_filing) then
    raise exception 'PAYROLL_STATUTORY_ROLLBACK_BLOCKED: a statutory table still holds rows. Archive and delete them deliberately first.';
  end if;
end $guard$;
drop function if exists wfo.fn_payroll_statutory_obligations(bigint, integer);
drop function if exists wfo.fn_payroll_statutory_save_authority(bigint, uuid, jsonb);
drop function if exists wfo.fn_payroll_statutory_record_payment(bigint, uuid, uuid, jsonb);
drop function if exists wfo.fn_payroll_statutory_record_filing(bigint, uuid, jsonb);
drop function if exists wfo.fn_payroll_statutory_void(bigint, text, uuid, text);
drop function if exists wfo.fn_payroll_statutory_payment_sheet(bigint, uuid, date, date);
drop table wfo.wfo_payroll_statutory_filing;
drop table wfo.wfo_payroll_statutory_payment;
drop table wfo.wfo_payroll_authority;
delete from supabase_migrations.schema_migrations where version = '20261102200000';
notify pgrst, 'reload schema';
commit;

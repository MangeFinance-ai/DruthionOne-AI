-- Rollback for 20 (run 20b's rollback first if 20b was applied).
begin;
drop function if exists wfo.fn_payroll_register(uuid);
drop function if exists wfo.fn_payslip_document(uuid, boolean, uuid);
drop function if exists wfo.fn_payslip_templates(uuid);
drop function if exists wfo.fn_payslip_access(uuid, boolean);
drop table if exists wfo.wfo_payroll_download_log;
delete from supabase_migrations.schema_migrations where version = '20261030200000';
notify pgrst, 'reload schema';
commit;

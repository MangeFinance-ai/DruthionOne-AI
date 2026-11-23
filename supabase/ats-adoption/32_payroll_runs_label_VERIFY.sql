-- Read-only. Run after file 32.
select interface_id, interface_code, interface_name, route, component_key from admin.application_interface where interface_code = 'MFIN_MONTHLY_PAYROLL';
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102140000' and name = 'payroll_runs_label') as present;

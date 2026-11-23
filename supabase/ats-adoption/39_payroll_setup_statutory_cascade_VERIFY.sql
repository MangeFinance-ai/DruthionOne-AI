-- Read-only. Run after file 39.
select t.table_name, position('delete from ' || t.table_name in d) > 0 as named_in_cascade,
       position('delete from ' || t.table_name in d) < position('delete from wfo.wfo_employee ' in d) as before_employees
from (values ('wfo.wfo_payroll_statutory_payment'), ('wfo.wfo_payroll_statutory_filing'), ('wfo.wfo_payroll_authority'), ('wfo.wfo_payroll_calendar')) t(table_name),
     (select pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure) as d) s;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102210000' and name = 'payroll_setup_statutory_cascade') as present;
-- The md5 after file 39 (record it as the guard value for the next cascade file).
select md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) as cascade_md5_now;

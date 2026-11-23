-- Read-only. Run after file 28.
select 'cascade names both new tables' as check_name,
  position('wfo.wfo_employee_bank_account' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0
  and position('wfo.wfo_employee_tax_profile' in pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) > 0 as ok;
select 'new deletes come before the employee delete' as check_name,
  position('delete from wfo.wfo_employee_bank_account' in d) < position('delete from wfo.wfo_employee ' in d) as ok
from (select pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure) as d) s;
select 'ledger row' as check_name, exists (select 1 from supabase_migrations.schema_migrations where version = '20261102110000' and name = 'payroll_people_cascade') as ok;
-- The md5 after file 28 (record it as the guard value for the next cascade file).
select md5(pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure)) as cascade_md5_now;

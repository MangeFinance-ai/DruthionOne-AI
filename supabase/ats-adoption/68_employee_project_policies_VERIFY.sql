-- READ-ONLY VERIFY for file 68. Run AFTER applying. Each of the four policies must name both WFO_RES_ASSIGNMENT and WFO_HR_EMPLOYEE.
select policyname, cmd, (coalesce(qual, '') || coalesce(with_check, '')) like '%WFO_RES_ASSIGNMENT%' as res_assignment, (coalesce(qual, '') || coalesce(with_check, '')) like '%WFO_HR_EMPLOYEE%' as hr_employee
  from pg_policies where schemaname = 'wfo' and tablename = 'wfo_employee_project' order by policyname;
select version, name from supabase_migrations.schema_migrations where version = '20261112280000';

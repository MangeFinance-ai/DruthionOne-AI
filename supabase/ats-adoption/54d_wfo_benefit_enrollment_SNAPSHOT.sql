-- SNAPSHOT for file 54d. READ-ONLY. Run BEFORE applying and paste the output.
-- expected: table false, both functions 0
select to_regclass('wfo.wfo_benefit_enrollment') is not null as table_exists,
       (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_benefit_enrollments_list', 'fn_benefit_enrollment_save')) as functions;
select version, name from supabase_migrations.schema_migrations where version in ('20261112232000', '20261112233000') order by 1;

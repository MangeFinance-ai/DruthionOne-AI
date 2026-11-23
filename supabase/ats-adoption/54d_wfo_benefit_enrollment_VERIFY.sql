-- VERIFY for file 54d. READ-ONLY. Run AFTER applying and paste the output.
-- 1. table exists, RLS on, empty (expected: true, true, 0)
select to_regclass('wfo.wfo_benefit_enrollment') is not null as table_exists,
       (select relrowsecurity from pg_class where oid = 'wfo.wfo_benefit_enrollment'::regclass) as rls_on,
       (select count(*) from wfo.wfo_benefit_enrollment) as rows;
-- 2. nobody can read the table directly; anon cannot run the functions; authenticated can (expected: false, false, false, true, true)
select has_table_privilege('authenticated', 'wfo.wfo_benefit_enrollment', 'select') as auth_select, has_table_privilege('anon', 'wfo.wfo_benefit_enrollment', 'select') as anon_select,
       has_function_privilege('anon', 'wfo.fn_benefit_enrollments_list(uuid,boolean)', 'execute') as anon_list,
       has_function_privilege('authenticated', 'wfo.fn_benefit_enrollments_list(uuid,boolean)', 'execute') as auth_list,
       has_function_privilege('authenticated', 'wfo.fn_benefit_enrollment_save(uuid,uuid,jsonb)', 'execute') as auth_save;
-- 3. the immutable trigger is there (expected: 1 row)
select tgname from pg_trigger where tgrelid = 'wfo.wfo_benefit_enrollment'::regclass and tgname = 'trg_wfo_benefit_enrollment_immutable';
-- 4. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112233000';

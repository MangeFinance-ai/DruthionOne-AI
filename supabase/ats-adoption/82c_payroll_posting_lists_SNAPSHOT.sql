-- SNAPSHOT for file 82c. READ-ONLY. ONE row; paste the single cell.
-- Expected: file82b_applied 1, file82c_applied 0, newer 0, functions_exist 0, read_org_md5_matches true, has_privilege_exists 1, required_roles 2 (SALARY_EXPENSE, PAYROLL_PAYABLE), tables_exist 3.
select jsonb_build_object(
 'file82b_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076700'),
 'file82c_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076800'),
 'newer', (select count(*) from supabase_migrations.schema_migrations where version > '20261119076700' and version <> '20261119076800'),
 'functions_exist', (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_legal_entities', 'fn_mfin_payroll_runs')),
 'read_org_md5_matches', (select bool_and(md5(prosrc) = 'ab77c039de21deccbfc31caf286c6542') from pg_proc where pronamespace = 'mfin'::regnamespace and proname = 'fn_mfin_read_org'),
 'has_privilege_exists', (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname = 'fn_mfin_has_privilege'),
 'required_roles', (select jsonb_agg(role_code order by role_code) from mfin.payroll_account_role where is_required),
 'tables_exist', (select count(*) from pg_class where oid in (to_regclass('mfin.payroll_run_posting'), to_regclass('mfin.payroll_run_posting_exclusion'), to_regclass('mfin.payroll_account_map')))
) as snapshot82c;

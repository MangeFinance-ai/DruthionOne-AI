-- VERIFY for file 73. READ-ONLY. Run AFTER applying and paste the output.
-- 1. objects exist (expected: 2 tables, 5 functions, 1 trigger, 7 roles, 0 map rows)
select (select count(*) from pg_class where relnamespace = 'mfin'::regnamespace and relname in ('payroll_account_role', 'payroll_account_map')) as tables,
       (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_account_refusal','fn_mfin_payroll_account_map_guard','fn_mfin_payroll_account_map_list','fn_mfin_payroll_account_map_save','fn_mfin_payroll_account_map_readiness')) as functions,
       (select count(*) from pg_trigger where tgrelid = 'mfin.payroll_account_map'::regclass and tgname = 'trg_mfin_payroll_account_map_guard' and not tgisinternal) as triggers,
       (select count(*) from mfin.payroll_account_role) as roles, (select count(*) from mfin.payroll_account_map) as mappings;
-- 2. the seven roles (expected: SALARY_EXPENSE, EMPLOYER_TAX_EXPENSE, EMPLOYER_BENEFIT_EXPENSE, PAYROLL_PAYABLE, STATUTORY_LIABILITY, EMPLOYEE_RECOVERY_RECEIVABLE, PAYROLL_OTHER_PAYABLE; is_required true only for SALARY_EXPENSE and PAYROLL_PAYABLE)
select role_code, keyed_by, is_required, allowed_account_types from mfin.payroll_account_role order by display_order;
-- 3. grants (expected: false, false, false, false for the tables; true, true, true for authenticated on the three user functions; false, false for anon; false, false for authenticated on the two internal helpers)
select has_table_privilege('authenticated', 'mfin.payroll_account_role', 'select') as t_role_auth, has_table_privilege('anon', 'mfin.payroll_account_role', 'select') as t_role_anon,
       has_table_privilege('authenticated', 'mfin.payroll_account_map', 'select') as t_map_auth, has_table_privilege('anon', 'mfin.payroll_account_map', 'select') as t_map_anon,
       has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_map_list(uuid)', 'execute') as list_auth, has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_map_save(uuid,jsonb)', 'execute') as save_auth,
       has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_map_readiness(uuid)', 'execute') as ready_auth, has_function_privilege('anon', 'mfin.fn_mfin_payroll_account_map_list(uuid)', 'execute') as list_anon,
       has_function_privilege('anon', 'mfin.fn_mfin_payroll_account_map_save(uuid,jsonb)', 'execute') as save_anon,
       has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_refusal(uuid,uuid,text)', 'execute') as helper_auth, has_function_privilege('authenticated', 'mfin.fn_mfin_payroll_account_map_guard()', 'execute') as guard_auth;
-- 4. security flags (expected: all three user functions and both helpers prosecdef = true with search_path set)
select proname, prosecdef, proconfig from pg_proc where pronamespace = 'mfin'::regnamespace and proname like 'fn\_mfin\_payroll\_account%' escape '\' order by 1;
-- 5. row security and the standing policies (expected: role table rowsecurity true with 1 policy; map table rowsecurity true with 2 policies, all RESTRICTIVE)
select c.relname, c.relrowsecurity, (select count(*) from pg_policies p where p.schemaname = 'mfin' and p.tablename = c.relname and p.permissive = 'RESTRICTIVE') as restrictive_policies
from pg_class c where c.relnamespace = 'mfin'::regnamespace and c.relname in ('payroll_account_role', 'payroll_account_map') order by 1;
-- 6. no existing function was changed: the baselines of the ledger helpers are the ones in Appendix A2 of the spec (expected: overloads 1 and md5_matches true on each row)
with base(sch, fn, expected) as (values
  ('mfin','fn_mfin_post_document','e63335424cdb2bbd5fe5dc7dc5cc0ae9'), ('mfin','fn_mfin_batch_for','4478b138e8859acb2c241aa82b6c6e49'),
  ('mfin','fn_mfin_period_for_date','1c4ce54743d74fda706115b4923ef31b'), ('mfin','fn_mfin_reverse_journal','a82fe1b8f22d1a511543ca7f77f57dc4'),
  ('mfin','fn_mfin_account_by_code','5867bd6fbbec537ad8aff8a69b73b4ab'))
select b.sch || '.' || b.fn as fn, count(p.oid) as overloads, bool_and(md5(p.prosrc) = b.expected) as md5_matches
from base b left join pg_proc p on p.pronamespace = b.sch::regnamespace and p.proname = b.fn group by b.sch, b.fn, b.expected order by 1;
-- 7. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261119073000';
-- 8. after applying, check what the grant-gap fixer logged (spec rule 19; expected: nothing new about the two new tables; report anything that appears)
select * from admin.grant_gap_fix_log order by 1 desc limit 5;

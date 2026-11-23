-- VERIFY for file 60. READ-ONLY. Run AFTER applying and paste the output.
-- 1. THE SEEDED ROWS: one draft row per place (expected: US 51 rows, India 36 rows, all draft, platform-owned)
select country_code, count(*) as rows, count(*) filter (where status = 'draft') as drafts, count(*) filter (where organization_id is null) as platform_rows from mfin.wage_tax_rule group by 1 order by 1;
-- 2. the ONLY rows that carry a method or a rate (expected: exactly 9 rows, US AK FL NH NV SD TN TX WA WY, method NONE, rate 0, draft)
select country_code, state_code, method, rate, status from mfin.wage_tax_rule where method is not null or rate is not null order by 1, 2;
-- 3. no slab and no approved rule was seeded (expected: 0, 0)
select (select count(*) from mfin.wage_tax_slab) as slabs, (select count(*) from mfin.wage_tax_rule where status = 'approved') as approved;
-- 4. nobody can read the tables directly; anon cannot run the estimate (expected: false, false, false)
select has_table_privilege('authenticated', 'mfin.wage_tax_rule', 'select') as auth_read, has_table_privilege('anon', 'mfin.wage_tax_rule', 'select') as anon_read,
       has_function_privilege('anon', 'mfin.fn_state_tax_estimate(uuid,numeric,date)', 'execute') as anon_estimate;
-- 5. the four functions and the freeze triggers exist (expected: 4, 3)
select (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_wage_tax_rules_list', 'fn_wage_tax_rule_save', 'fn_wage_tax_rule_approve', 'fn_state_tax_estimate')) as functions,
       (select count(*) from pg_trigger where tgname in ('trg_wage_tax_rule_freeze', 'trg_wage_tax_slab_freeze', 'trg_wage_tax_slab_insert_guard')) as triggers;
-- 6. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112271000';

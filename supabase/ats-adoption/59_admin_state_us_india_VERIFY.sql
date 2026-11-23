-- VERIFY for file 59. READ-ONLY. Run AFTER applying and paste the output.
-- 1. counts per country (expected: United States 51, India 36)
select c.country_code, count(*) from admin.state s join admin.country c using (country_id) group by 1 order by 1;
-- 2. the two old rows are unchanged (expected: AZ Arizona id 1, TG Telangana id 2)
select state_id, state_code, state_name, status from admin.state where state_id in (1, 2) order by 1;
-- 3. no duplicates (expected: 0 rows)
select country_id, state_code, count(*) from admin.state group by 1, 2 having count(*) > 1;
-- 4. DH is Dadra and Nagar Haveli and Daman and Diu (expected: 1 row)
select state_code, state_name from admin.state where state_code = 'DH';
-- 5. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112270000';

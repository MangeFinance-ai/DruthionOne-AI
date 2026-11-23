-- VERIFY for file 54a. READ-ONLY. Run AFTER applying and paste the output.
-- 1. both bodies are the new text (expected 891a96e79a656cb581832f5d1b11437b and 98661aca35f626ab7ba81fb058d537fa)
select p.proname, md5(p.prosrc) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_wfo_save_employee_tax_profile', 'fn_wfo_save_employee_bank_account') order by 1;
-- 2. anon cannot execute either (expected: both false); authenticated can (both true)
select has_function_privilege('anon', 'wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)', 'execute') as anon_tax, has_function_privilege('anon', 'wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'execute') as anon_bank,
       has_function_privilege('authenticated', 'wfo.fn_wfo_save_employee_tax_profile(uuid,jsonb)', 'execute') as auth_tax, has_function_privilege('authenticated', 'wfo.fn_wfo_save_employee_bank_account(uuid,jsonb)', 'execute') as auth_bank;
-- 3. nobody has more than one OPEN tax row (expected: 0 rows)
select employee_id, count(*) from wfo.wfo_employee_tax_profile where status and effective_to is null group by 1 having count(*) > 1;
-- 4. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112232000';

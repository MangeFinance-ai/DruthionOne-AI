-- VERIFY for file 63. READ-ONLY. Run AFTER applying and paste the output.
-- 1. both functions exist; users can run them, anon cannot (expected: 2, true, true, false, false)
select (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_set_employee_legal_entity', 'fn_org_legal_entities')) as functions,
       has_function_privilege('authenticated', 'wfo.fn_set_employee_legal_entity(uuid,uuid)', 'execute') as auth_set, has_function_privilege('authenticated', 'wfo.fn_org_legal_entities(bigint)', 'execute') as auth_list,
       has_function_privilege('anon', 'wfo.fn_set_employee_legal_entity(uuid,uuid)', 'execute') as anon_set, has_function_privilege('anon', 'wfo.fn_org_legal_entities(bigint)', 'execute') as anon_list;
-- 2. nothing was assigned by applying it (expected: the same counts as the SNAPSHOT)
select organization_id, count(*) as without_entity from wfo.wfo_employee where employment_status = 'active' and legal_entity_uuid is null group by 1 order by 1;
-- 3. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112275000';

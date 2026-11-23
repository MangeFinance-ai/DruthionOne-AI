-- SNAPSHOT for file 63. READ-ONLY. Run BEFORE applying and paste the output. Expected: 0 functions.
select count(*) as functions from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_set_employee_legal_entity', 'fn_org_legal_entities');
-- the people it will be used for (needs file 41 applied): active employees with no legal entity, by organization
select organization_id, count(*) as without_entity from wfo.wfo_employee where employment_status = 'active' and legal_entity_uuid is null group by 1 order by 1;

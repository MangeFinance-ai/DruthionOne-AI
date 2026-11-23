-- READ-ONLY verification for file 41a (generator_entity_scoped_components, ledger 20261112105000). Run AFTER applying it. Nothing here writes.

-- 1. The function body is the intended one (expected md5 is in the file's header and postcheck) and contains the entity condition twice.
select md5(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure)) as body_md5,
       (length(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure))
        - length(replace(pg_get_functiondef('wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure), 'cc.legal_entity_uuid = v_emp.legal_entity_uuid', '')))
        / length('cc.legal_entity_uuid = v_emp.legal_entity_uuid') as entity_conditions;

-- 2. Grants unchanged: security definer; authenticated can execute; anon and public cannot.
select p.prosecdef as security_definer, has_function_privilege('authenticated', p.oid, 'execute') as authenticated_exec,
       has_function_privilege('anon', p.oid, 'execute') as anon_exec, has_function_privilege('public', p.oid, 'execute') as public_exec
from pg_proc p where p.oid = 'wfo.fn_wfo_generate_payroll_run(bigint,date)'::regprocedure;

-- 3. Components by scope (today: all 16 name no entity, so nothing changes for any run).
select organization_id, count(*) filter (where legal_entity_uuid is null and legal_entity_id is null) as every_entity,
       count(*) filter (where legal_entity_uuid is not null) as one_entity_uuid, count(*) filter (where legal_entity_id is not null) as old_bigint_entity_still_skipped
from wfo.wfo_payroll_component_config group by organization_id order by 1;

-- 4. Runs, payslips and run totals are unchanged by this file (it writes nothing): the October and November test runs read the same.
select run_id, organization_id, status, currency_code, total_gross, total_deductions, total_net, employee_count from wfo.wfo_payroll_run order by created_at;

-- 5. The ledger row.
select version, name from supabase_migrations.schema_migrations where version = '20261112105000';

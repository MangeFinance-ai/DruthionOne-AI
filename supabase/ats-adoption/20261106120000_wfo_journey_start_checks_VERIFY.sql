-- READ-ONLY verify for 20261106120000.
select pg_get_functiondef('wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)'::regprocedure) ilike '%JOURNEY_START_CHECKS begin%' as checks_present,
       has_function_privilege('authenticated', 'wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)', 'EXECUTE') as authenticated_can_execute,
       has_function_privilege('anon', 'wfo.fn_start_employee_journey(uuid, text, uuid, jsonb)', 'EXECUTE') as anon_can_execute;  -- expect true, true, false

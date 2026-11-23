-- VERIFY for 20261113100000_payroll_setup_steps. Read only. Run after applying; every row should say true, and steps_marked shows what is marked per organization.
select
  exists (select 1 from supabase_migrations.schema_migrations where version = '20261113100000')                              as ledger_row,
  (select relrowsecurity from pg_class where oid = 'wfo.wfo_payroll_setup_step'::regclass)                                as rls_on,
  not has_table_privilege('authenticated', 'wfo.wfo_payroll_setup_step', 'select')                                         as no_direct_read,
  (select prosecdef from pg_proc where oid = 'wfo.fn_wfo_set_payroll_setup_step(bigint,text,boolean)'::regprocedure)
    and has_function_privilege('authenticated', 'wfo.fn_wfo_set_payroll_setup_step(bigint,text,boolean)', 'execute')
    and not has_function_privilege('anon', 'wfo.fn_wfo_set_payroll_setup_step(bigint,text,boolean)', 'execute')           as set_fn_ok,
  (select prosecdef from pg_proc where oid = 'wfo.fn_wfo_payroll_setup_steps(bigint)'::regprocedure)
    and has_function_privilege('authenticated', 'wfo.fn_wfo_payroll_setup_steps(bigint)', 'execute')
    and not has_function_privilege('anon', 'wfo.fn_wfo_payroll_setup_steps(bigint)', 'execute')                            as read_fn_ok,
  (select coalesce(string_agg(organization_id || ': ' || n, ', '), 'none yet')
     from (select organization_id, count(*) n from wfo.wfo_payroll_setup_step group by organization_id) x)                as steps_marked;

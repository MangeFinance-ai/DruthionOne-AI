-- VERIFY for file 75. READ-ONLY. Run AFTER applying; it returns ONE row (paste the single cell).
-- Expected: columns 4, ledger 1, bad_totals 0, every function overloads 1 / secdef true / the search_path shown / md5 changed true, and the employer_by_run totals equal the SNAPSHOT preview.
select jsonb_build_object(
 'columns', (select count(*) from information_schema.columns where table_schema = 'wfo'
     and ((table_name = 'wfo_payslip' and column_name in ('employer_cost', 'total_cost')) or (table_name = 'wfo_payroll_run' and column_name in ('total_employer_cost', 'total_cost')))),
 'ledger', (select count(*) from supabase_migrations.schema_migrations where version = '20261119075000'),
 'functions', (select jsonb_agg(jsonb_build_object('fn', b.fn, 'overloads', (select count(*) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn),
        'secdef', (select bool_and(p.prosecdef) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn),
        'cfg', (select min(p.proconfig::text) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn),
        'md5', (select min(md5(p.prosrc)) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn),
        'changed', (select bool_and(md5(p.prosrc) <> b.old_md5) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn)) order by b.fn)
     from (values ('fn_payslip_recalc','da745a9c5614a8742ff5bb97ca8c8de6'),('fn_wfo_payroll_runs','96713b21d46c399171a7e17b2f1260d1'),('fn_wfo_payroll_run_detail','b6969a9a522835e1bd83f249cb95d565'),('fn_payroll_register','aaa4ff123437ade70c4c2fe592e307ab'),('fn_payroll_report_department_cost','baec91e489d59b4376950faf7e1a5696')) as b(fn, old_md5)),
 'bad_totals', (select count(*) from wfo.wfo_payslip where total_cost is distinct from coalesce(gross_pay, 0) + employer_cost),
 'bad_run_totals', (select count(*) from wfo.wfo_payroll_run r where total_cost is distinct from coalesce((select sum(p.total_cost) from wfo.wfo_payslip p where p.run_id = r.run_id), 0)),
 'employer_by_run', (select coalesce(jsonb_agg(jsonb_build_object('status', status, 'runs', c, 'employer', e, 'total_cost', t) order by status), '[]')
     from (select status, count(*) c, sum(total_employer_cost) e, sum(total_cost) t from wfo.wfo_payroll_run group by 1) x),
 'untouched_md5s', (select jsonb_agg(jsonb_build_object('fn', p.proname, 'md5', md5(p.prosrc)) order by p.proname) from pg_proc p where p.pronamespace = 'wfo'::regnamespace
     and p.proname in ('fn_wfo_generate_payroll_run', 'fn_wfo_generate_payroll_run_for_entity', 'fn_wfo_approve_payroll_run', 'fn_payroll_readiness'))
) as verify75;
-- Expected untouched md5s (file 74): fn_payroll_readiness 6b200dad002281c0d5a1c500f8614def, fn_wfo_approve_payroll_run 37c1e9f6d4d6e6cad718113f329fab8f, fn_wfo_generate_payroll_run 4633db4cce8086b7ca5f2c9275e92398, fn_wfo_generate_payroll_run_for_entity 985cff7ee4a82ee463f520a937a1c17b.

-- SNAPSHOT for file 75. READ-ONLY. Run BEFORE applying; it returns ONE row (paste the single cell).
-- Expected: file74_applied 1, file75_applied 0, newer 0, columns_exist [], extra_triggers [], every md5 equals its baseline, overloads 1.
select jsonb_build_object(
 'file74_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119074000'),
 'file75_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119075000'),
 'newer', (select count(*) from supabase_migrations.schema_migrations where version > '20261119075000'),
 'columns_exist', (select coalesce(jsonb_agg(table_name || '.' || column_name), '[]') from information_schema.columns where table_schema = 'wfo'
     and ((table_name = 'wfo_payslip' and column_name in ('employer_cost', 'total_cost')) or (table_name = 'wfo_payroll_run' and column_name in ('total_employer_cost', 'total_cost')))),
 'extra_triggers', (select coalesce(jsonb_agg(c.relname || '.' || t.tgname), '[]') from pg_trigger t join pg_class c on c.oid = t.tgrelid
     where not t.tgisinternal and c.relnamespace = 'wfo'::regnamespace
       and ((c.relname = 'wfo_payroll_run' and t.tgname not in ('trg_wfo_00_entity_in_org', 'trg_wfo_10_entity_currency', 'trg_wfo_20_run_entity_required'))
         or (c.relname = 'wfo_payslip' and t.tgname not in ('trg_wfo_00_entity_in_org', 'trg_wfo_10_entity_currency')))),
 'functions', (select jsonb_agg(jsonb_build_object('fn', b.fn, 'overloads', (select count(*) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn),
        'md5_matches', (select bool_and(md5(p.prosrc) = b.expected) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn)) order by b.fn)
     from (values ('fn_payslip_recalc','da745a9c5614a8742ff5bb97ca8c8de6'),('fn_wfo_payroll_runs','96713b21d46c399171a7e17b2f1260d1'),('fn_wfo_payroll_run_detail','b6969a9a522835e1bd83f249cb95d565'),('fn_payroll_register','aaa4ff123437ade70c4c2fe592e307ab'),('fn_payroll_report_department_cost','baec91e489d59b4376950faf7e1a5696')) as b(fn, expected)),
 'preview_employer_lines', (select coalesce(jsonb_agg(jsonb_build_object('org', x.organization_id, 'currency', x.currency_code, 'lines', x.n, 'employer_amount', x.amt) order by x.organization_id, x.currency_code), '[]')
     from (select p.organization_id, p.currency_code, count(*) n, sum(d.amount) amt from wfo.wfo_payslip_deduction d join wfo.wfo_payslip p on p.payslip_id = d.payslip_id where d.borne_by = 'employer' group by 1, 2) x),
 'payslips', (select count(*) from wfo.wfo_payslip), 'runs', (select count(*) from wfo.wfo_payroll_run)
) as snapshot75;

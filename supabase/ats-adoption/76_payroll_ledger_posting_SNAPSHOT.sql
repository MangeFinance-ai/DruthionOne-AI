-- SNAPSHOT for file 76. READ-ONLY. Run BEFORE applying; it returns ONE row (paste the single cell).
-- Expected: file75_applied 1, file76_applied 0, newer 0, nothing_exists all zeros, every helper md5_matches true with overloads 1, payroll_journals 0, interface_posting 0 (file 82 adds it).
select jsonb_build_object(
 'ledger_top3', (select jsonb_agg(jsonb_build_object('version', version, 'name', name) order by version desc) from (select * from supabase_migrations.schema_migrations order by version desc limit 3) t),
 'file73_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119073000'),
 'file74_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119074000'),
 'file75_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119075000'),
 'file76_applied', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076000'),
 'newer', (select count(*) from supabase_migrations.schema_migrations where version > '20261119076000'),
 'nothing_exists', jsonb_build_object(
    'tables', (select count(*) from pg_class where relnamespace = 'mfin'::regnamespace and relname in ('payroll_run_posting', 'payroll_posting_line', 'payroll_run_posting_exclusion', 'v_payroll_effective_deduction')),
    'functions', (select count(*) from pg_proc where pronamespace = 'mfin'::regnamespace and proname in ('fn_mfin_payroll_build_lines','fn_mfin_payroll_post_check','fn_mfin_payroll_post_preview','fn_mfin_payroll_post_run','fn_mfin_payroll_reverse_posting','fn_mfin_payroll_exclude_run','fn_mfin_payroll_integration_errors','fn_mfin_payroll_run_is_posted','fn_mfin_guard_payroll_posting_line','fn_mfin_guard_payroll_run_posting'))),
 'helpers', (select jsonb_agg(jsonb_build_object('fn', b.s || '.' || b.fn, 'overloads', (select count(*) from pg_proc p where p.pronamespace = b.s::regnamespace and p.proname = b.fn),
        'md5_matches', (select bool_and(md5(p.prosrc) = b.expected) from pg_proc p where p.pronamespace = b.s::regnamespace and p.proname = b.fn)) order by b.fn)
     from (values ('mfin','fn_mfin_batch_for','4478b138e8859acb2c241aa82b6c6e49'),('mfin','fn_mfin_period_for_date','1c4ce54743d74fda706115b4923ef31b'),('mfin','fn_mfin_reverse_journal','a82fe1b8f22d1a511543ca7f77f57dc4'),('mfin','fn_mfin_read_org','ab77c039de21deccbfc31caf286c6542'),('mfin','fn_mfin_write_org','3bae21ac1f73247acd8586e116ba0db9'),('mfin','fn_mfin_guard_journal_entry_immutable','424ffa4ebd2fa14330f0da59c1954ab0'),('wfo','check_payslip_lock','002bb24c25970765a1390661a649316d')) as b(s, fn, expected)),
 'lock_secdef', (select prosecdef from pg_proc where pronamespace = 'wfo'::regnamespace and proname = 'check_payslip_lock'),
 'payroll_journals', (select count(*) from mfin.journal_entry where source_document_type = 'PAYROLL_RUN'),
 'interface_posting', (select count(*) from admin.application_interface where interface_code = 'MFIN_PAYROLL_POSTING'),
 'entities', (select jsonb_agg(jsonb_build_object('org', le.organization_id, 'entity', le.legal_entity_code, 'ccy', btrim(le.functional_currency_code),
        'primary_books', (select count(*) from mfin.accounting_book b where b.legal_entity_id = le.id and b.book_type = 'PRIMARY' and b.status = 'ACTIVE'),
        'mapped_roles', (select count(*) from mfin.payroll_account_map m where m.legal_entity_id = le.id and m.status = 'ACTIVE')) order by le.organization_id, le.legal_entity_code)
     from mfin.legal_entity le where upper(le.status) = 'ACTIVE'),
 'runs_by_status', (select jsonb_agg(jsonb_build_object('status', status, 'runs', c) order by status) from (select status, count(*) c from wfo.wfo_payroll_run group by 1) x)
) as snapshot76;

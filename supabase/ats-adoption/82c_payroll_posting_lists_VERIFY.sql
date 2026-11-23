-- VERIFY for file 82c. READ-ONLY. ONE row; paste the single cell.
-- Expected: ledger 1, both functions present (secdef true, cfg mfin/admin/wfo/pg_temp, stable), granted to authenticated, none to anon or public, no other function changed (read_org md5 matches).
select jsonb_build_object(
 'ledger', (select count(*) from supabase_migrations.schema_migrations where version = '20261119076800'),
 'functions', (select jsonb_agg(jsonb_build_object('fn', p.proname, 'args', pg_get_function_identity_arguments(p.oid), 'secdef', p.prosecdef, 'volatility', p.provolatile, 'cfg', p.proconfig,
        'authenticated', has_function_privilege('authenticated', p.oid, 'execute'), 'anon', has_function_privilege('anon', p.oid, 'execute'), 'public', exists (select 1 from aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a where a.grantee = 0 and a.privilege_type = 'EXECUTE')) order by p.proname)
     from pg_proc p where p.pronamespace = 'mfin'::regnamespace and p.proname in ('fn_mfin_payroll_legal_entities', 'fn_mfin_payroll_runs')),
 'read_org_md5_matches', (select bool_and(md5(prosrc) = 'ab77c039de21deccbfc31caf286c6542') from pg_proc where pronamespace = 'mfin'::regnamespace and proname = 'fn_mfin_read_org'),
 'postings', (select count(*) from mfin.payroll_run_posting)
) as verify82c;

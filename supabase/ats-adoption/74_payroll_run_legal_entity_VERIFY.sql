-- VERIFY for file 74. READ-ONLY. Run AFTER applying and paste the output.
-- 1. objects exist (expected: 2 functions, 1 trigger, 1 index, ledger row 1)
select (select count(*) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_wfo_generate_payroll_run_for_entity','fn_wfo_require_run_entity')) as functions,
       (select count(*) from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and not tgisinternal and tgname = 'trg_wfo_20_run_entity_required') as triggers,
       (select count(*) from pg_indexes where schemaname = 'wfo' and indexname = 'wfo_payroll_run_entity_month_uq') as indexes,
       (select count(*) from supabase_migrations.schema_migrations where version = '20261119074000') as ledger_row;
-- 2. the four functions: one of each name, SECURITY DEFINER, search_path = wfo, pg_temp (expected: overloads 1 and prosecdef true on every row). RECORD the md5 values below in the next session's header.
select p.proname, count(*) over (partition by p.proname) as overloads, p.prosecdef, p.proconfig, md5(p.prosrc) as new_md5
from pg_proc p where p.pronamespace = 'wfo'::regnamespace
  and p.proname in ('fn_wfo_generate_payroll_run','fn_wfo_generate_payroll_run_for_entity','fn_wfo_approve_payroll_run','fn_payroll_readiness') order by 1;
-- 3. the three replaced functions no longer have the old md5 (expected: changed = true on every row)
with base(fn, old_md5) as (values
  ('fn_wfo_generate_payroll_run','779982c5e2744b08234e565dd194149d'), ('fn_wfo_approve_payroll_run','43c8328f46fee0beabf3411141fad098'), ('fn_payroll_readiness','82e918054b7adfcacf31458b40485a6b'))
select 'wfo.' || b.fn as fn, md5(p.prosrc) <> b.old_md5 as changed from base b join pg_proc p on p.pronamespace = 'wfo'::regnamespace and p.proname = b.fn order by 1;
-- 4. grants (expected: false, true, false for the new generator: anon, authenticated, public-callable internal trigger function none)
select has_function_privilege('anon', 'wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)', 'execute') as anon_new,
       has_function_privilege('authenticated', 'wfo.fn_wfo_generate_payroll_run_for_entity(bigint,date,uuid)', 'execute') as auth_new,
       has_function_privilege('authenticated', 'wfo.fn_wfo_require_run_entity()', 'execute') as auth_trigger_fn,
       has_function_privilege('anon', 'wfo.fn_wfo_generate_payroll_run(bigint,date)', 'execute') as anon_old,
       has_function_privilege('authenticated', 'wfo.fn_wfo_generate_payroll_run(bigint,date)', 'execute') as auth_old;
-- 5. trigger order on the run table (expected: trg_wfo_00_entity_in_org, trg_wfo_10_entity_currency, trg_wfo_20_run_entity_required in that order, plus any others you already had)
select tgname from pg_trigger where tgrelid = 'wfo.wfo_payroll_run'::regclass and not tgisinternal order by tgname;
-- 6. nothing in the data changed: the same counts as the SNAPSHOT (legacy runs still without an entity)
select status, count(*) as runs, count(legal_entity_uuid) as with_entity from wfo.wfo_payroll_run group by 1 order by 1;
-- 7. untouched functions still match the spec baselines (expected: overloads 1 and md5_matches true)
with base(sch, fn, expected) as (values
  ('wfo','fn_set_employee_legal_entity','7887a0f8e6acd17841c3172383894663'), ('wfo','fn_org_legal_entities','63ac56da226dfaabb2362da7cf8507c1'),
  ('wfo','fn_payslip_recalc','da745a9c5614a8742ff5bb97ca8c8de6'), ('wfo','fn_wfo_publish_payroll_run','29ad64d967a21f6d3e9921cef3b3437d'), ('wfo','fn_wfo_cancel_payroll_run','a0d335121f276ba5df94ce6c522778ed'))
select b.sch || '.' || b.fn as fn, count(p.oid) as overloads, bool_and(md5(p.prosrc) = b.expected) as md5_matches
from base b left join pg_proc p on p.pronamespace = b.sch::regnamespace and p.proname = b.fn group by b.sch, b.fn, b.expected order by 1;
-- 8. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261119074000';
-- 9. the grant-gap fixer log: report anything new about wfo.wfo_payroll_run (expected: nothing newer than before)
select * from admin.grant_gap_fix_log order by 1 desc limit 5;

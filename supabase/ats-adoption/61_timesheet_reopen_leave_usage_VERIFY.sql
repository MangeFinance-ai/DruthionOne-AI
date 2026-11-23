-- VERIFY for file 61. READ-ONLY. Run AFTER applying and paste the output.
-- 1. the five bodies are the new text (expected md5s: guard 64a2c01aee833d4714e6fe69cf48af97, replace df9011d4a7ae447bb9c4523e35c4e16e, submit 1c5d81f00d01a8a0622115a87b6277cf, decide 6ef295f79b644ce776d54dea0a9845e7, my_timesheet ad14e2884b88450eb8479019489ce4b7)
select p.proname, md5(p.prosrc) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_wfo_timesheet_guard', 'fn_replace_timesheet_entries', 'fn_submit_my_timesheet', 'fn_decide_leave_request', 'fn_my_timesheet') order by 1;
-- 2. users can run the two reopen functions and nothing else new; anon none (expected: true, true, false, false, false, false)
select has_function_privilege('authenticated', 'wfo.fn_reopen_my_timesheet(date)', 'execute') as auth_reopen, has_function_privilege('authenticated', 'wfo.fn_hr_reopen_timesheet(uuid)', 'execute') as auth_hr_reopen,
       has_function_privilege('anon', 'wfo.fn_reopen_my_timesheet(date)', 'execute') as anon_reopen, has_function_privilege('anon', 'wfo.fn_hr_reopen_timesheet(uuid)', 'execute') as anon_hr_reopen,
       has_function_privilege('authenticated', 'wfo.fn_timesheet_autofill_leave(uuid)', 'execute') as auth_autofill, has_function_privilege('authenticated', 'wfo.fn_timesheet_leave_shortfall(uuid)', 'execute') as auth_shortfall;
-- 3. the usage trigger and the new ledger rule (expected: 1 row each)
select tgname from pg_trigger where tgrelid = 'wfo.wfo_timesheet'::regclass and tgname = 'trg_wfo_timesheet_leave_usage';
select conname from pg_constraint where conrelid = 'wfo.wfo_leave_ledger'::regclass and conname = 'wfo_leave_ledger_usage_source_chk';
-- 4. nothing was written (expected: 0, 0)
select (select count(*) from wfo.wfo_leave_ledger where timesheet_id is not null) as ledger_from_timesheets, (select count(*) from wfo.wfo_timesheet_leave_flag) as flags;
-- 5. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112272000';

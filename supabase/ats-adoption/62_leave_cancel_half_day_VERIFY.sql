-- VERIFY for file 62. READ-ONLY. Run AFTER applying and paste the output.
-- 1. bodies (expected: cancel b6f245e80902a685952d624f85737e2b, autofill 34178fcc99aae0266461f9066c0e4f1a)
select proname, md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_cancel_leave_request', 'fn_timesheet_autofill_leave') order by 1;
-- 2. the new checks (expected: 2 rows)
select conname from pg_constraint where conname in ('wfo_leave_request_days_whole_or_half_chk', 'wfo_timesheet_leave_flag_reason_chk');
-- 3. users cannot call the helpers; anon cannot cancel (expected: false, false, false)
select has_function_privilege('authenticated', 'wfo.fn_timesheet_unfill_leave(uuid)', 'execute') as auth_unfill, has_function_privilege('authenticated', 'wfo.fn_timesheet_autofill_leave(uuid)', 'execute') as auth_autofill,
       has_function_privilege('anon', 'wfo.fn_cancel_leave_request(uuid,integer,text)', 'execute') as anon_cancel;
-- 4. nothing was written (expected: 0)
select count(*) as cancel_flags from wfo.wfo_timesheet_leave_flag where reason like 'CANCEL%';
-- 5. the ledger row (expected: 1 row)
select version, name from supabase_migrations.schema_migrations where version = '20261112274000';

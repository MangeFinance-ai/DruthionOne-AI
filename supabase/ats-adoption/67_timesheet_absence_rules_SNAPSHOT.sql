-- READ-ONLY SNAPSHOT for file 67. Run BEFORE applying. prosrc md5 expected: replace df9011d4a7ae447bb9c4523e35c4e16e, submit 1c5d81f00d01a8a0622115a87b6277cf, mine ad14e2884b88450eb8479019489ce4b7 (file 61's text).
select p.oid::regprocedure::text as function, md5(p.prosrc) as md5_body from pg_proc p where p.oid in (to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)'), to_regprocedure('wfo.fn_submit_my_timesheet(date)'), to_regprocedure('wfo.fn_my_timesheet(date)')) order by 1;
select count(*) as leave_rows_on_sheets from wfo.wfo_timesheet_entry where row_kind = 'leave';

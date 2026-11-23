-- SNAPSHOT for file 61. READ-ONLY. Run BEFORE applying and paste the output.
-- 1. the five bodies it replaces (expected md5s: guard f59b39a20c7adcbef8f186532b818a8e, replace 410e7abed2bdecb67c1eaeeab445a2a4, submit d6822816cb0dd53466001ec552caf82e, decide 925816b0b38ff4e2cc36bbab8465592c, my_timesheet 20055baa5df1b610bfc800a63eaaa097)
select p.proname, md5(p.prosrc) from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_wfo_timesheet_guard', 'fn_replace_timesheet_entries', 'fn_submit_my_timesheet', 'fn_decide_leave_request', 'fn_my_timesheet') order by 1;
-- 2. rows it will meet (expected: no leave rows on timesheets)
select (select count(*) from wfo.wfo_timesheet) as sheets, (select count(*) from wfo.wfo_timesheet_entry) as entries, (select count(*) from wfo.wfo_timesheet_entry where row_kind = 'leave') as leave_entries,
       (select count(*) from wfo.wfo_leave_ledger) as ledger_rows, (select count(*) from wfo.wfo_leave_request where status = 'approved') as approved_requests;
-- 3. the ledger check it replaces
select c.conname, pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid = 'wfo.wfo_leave_ledger'::regclass and c.contype = 'c' and pg_get_constraintdef(c.oid) like '%USAGE_REVERSAL%';
-- 4. payroll runs that would lock weeks from reopening (dates and status only)
select organization_id, status, period_start, period_end, approved_at is not null as approved from wfo.wfo_payroll_run order by organization_id, period_start;

-- SNAPSHOT for file 62. READ-ONLY. Run BEFORE applying and paste the output.
-- 1. bodies (expected: cancel b0ff243426a780d55a7cdf80b30f34e7, autofill 0905904af1bafe61220024042cc17fee)
select proname, md5(prosrc) from pg_proc where pronamespace = 'wfo'::regnamespace and proname in ('fn_cancel_leave_request', 'fn_timesheet_autofill_leave') order by 1;
-- 2. the two checks it replaces
select c.conrelid::regclass, c.conname, pg_get_constraintdef(c.oid) from pg_constraint c where c.conrelid in ('wfo.wfo_leave_request'::regclass, 'wfo.wfo_timesheet_leave_flag'::regclass) and c.contype = 'c'
   and (pg_get_constraintdef(c.oid) like '%trunc(days)%' or pg_get_constraintdef(c.oid) like '%SHEET_SUBMITTED%');
-- 3. rows it meets (half-day requests that exist today can only be 0)
select (select count(*) from wfo.wfo_leave_request where half_day_flag is not null) as half_day_requests, (select count(*) from wfo.wfo_leave_request where status = 'approved') as approved_requests,
       (select count(*) from wfo.wfo_timesheet_leave_flag) as flags;

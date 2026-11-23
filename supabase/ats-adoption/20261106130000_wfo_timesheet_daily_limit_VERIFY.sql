-- READ-ONLY verify for 20261106130000.
select exists (select 1 from pg_trigger where tgrelid = 'wfo.wfo_timesheet_entry'::regclass and tgname = 'trg_wfo_timesheet_daily_limit' and tgdeferrable and tginitdeferred) as trigger_deferred,
       (select count(*) from (select 1 from wfo.wfo_timesheet_entry group by organization_id, employee_id, work_date having sum(coalesce(hours, 0)) > 8) d) as person_days_over_8;

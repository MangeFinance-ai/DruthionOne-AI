-- READ ONLY. Verify 20261022180000_wfo_my_timesheet_weeks_PROPOSED.sql after it is applied. Every statement is a SELECT.

select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.proconfig as settings,
       pg_get_function_result(p.oid) as result_shape, md5(pg_get_functiondef(p.oid)) as live_md5
from pg_proc p where p.oid = to_regprocedure('wfo.fn_my_timesheet_weeks(date,date)');

-- Expect authenticated = true, anon = false, public = false.
select has_function_privilege('authenticated', 'wfo.fn_my_timesheet_weeks(date,date)', 'EXECUTE') as authenticated_execute,
       has_function_privilege('anon', 'wfo.fn_my_timesheet_weeks(date,date)', 'EXECUTE')          as anon_execute,
       exists (select 1 from pg_proc p, aclexplode(p.proacl) a
               where p.oid = to_regprocedure('wfo.fn_my_timesheet_weeks(date,date)') and a.grantee = 0) as public_execute;

-- The same figures the function derives, for the last 13 weeks of every active employee (compare with the screen).
select e.employee_number, t.week_start, t.status, t.total_hours,
       coalesce(sum(en.hours) filter (where en.is_billable), 0)     as billable_hours,
       coalesce(sum(en.hours) filter (where not en.is_billable), 0) as non_billable_hours
from wfo.wfo_timesheet t
join wfo.wfo_employee e on e.organization_id = t.organization_id and e.employee_id = t.employee_id
left join wfo.wfo_timesheet_entry en on en.timesheet_id = t.timesheet_id
where t.week_start >= current_date - 91
group by e.employee_number, t.week_start, t.status, t.total_hours
order by e.employee_number, t.week_start desc;

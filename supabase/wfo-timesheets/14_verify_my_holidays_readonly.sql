-- READ ONLY. Verify 20261022170000_wfo_my_holidays_PROPOSED.sql after it is applied. Every statement is a SELECT.

select p.oid::regprocedure as signature, p.prosecdef as security_definer, p.provolatile as volatility,
       p.proconfig as settings, md5(pg_get_functiondef(p.oid)) as live_md5
from pg_proc p where p.oid = to_regprocedure('wfo.fn_my_holidays(integer,uuid)');

-- Expect authenticated = true, anon = false, public = false.
select has_function_privilege('authenticated', 'wfo.fn_my_holidays(integer,uuid)', 'EXECUTE') as authenticated_execute,
       has_function_privilege('anon', 'wfo.fn_my_holidays(integer,uuid)', 'EXECUTE')          as anon_execute,
       exists (select 1 from pg_proc p, aclexplode(p.proacl) a
               where p.oid = to_regprocedure('wfo.fn_my_holidays(integer,uuid)') and a.grantee = 0) as public_execute;

-- Holiday table policies unchanged (expect only active_organization_only, must_change_password_guard, *_cfg_select).
select tablename, policyname, cmd, qual from pg_policies
where schemaname = 'wfo' and tablename in ('wfo_holiday','wfo_holiday_calendar') order by tablename, policyname;

-- What each active employee's default calendar would be (the function's rule), per organization.
select e.organization_id, e.employee_number, e.first_name || ' ' || e.last_name as employee,
       ol.country_id as work_location_country,
       (select coalesce(co.country_name, 'Organization default') from wfo.wfo_holiday_calendar c
          left join admin.country co on co.country_id = c.country_id
         where c.organization_id = e.organization_id and c.is_active and (c.country_id = ol.country_id or c.country_id is null)
         order by (c.country_id is not null) desc limit 1) as default_calendar
from wfo.wfo_employee e
left join admin.organization_location ol on ol.id = e.work_location_id
where e.employment_status in ('active','on_leave','on_notice')
order by e.organization_id, e.employee_number;

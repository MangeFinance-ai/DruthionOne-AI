-- READ-ONLY SNAPSHOT for file 64. Run BEFORE applying. Expected: one row; md5 91bcd2fac399d65dec600c63f743020b (the guard in the file); the helpers do not exist yet.
select p.oid::regprocedure::text as function, md5(pg_get_functiondef(p.oid)) as md5_def, md5(p.prosrc) as md5_body, p.proacl::text as acl
from pg_proc p where p.oid = to_regprocedure('wfo.fn_leave_resolve_request(bigint,uuid,uuid,date,date,uuid,boolean)');
select to_regprocedure('wfo.fn_leave_employee_country(bigint,uuid)') as must_be_null_1, to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') as must_be_null_2;
-- Context for the owner: how many employees have a work location, an entity, and which country each path would give (read only).
select count(*) as employees, count(work_location_id) as with_work_location, count(legal_entity_uuid) as with_legal_entity from wfo.wfo_employee where employment_status in ('active', 'on_leave', 'on_notice');
select (select count(*) from wfo.wfo_leave_type) as leave_types, (select count(*) from wfo.wfo_leave_policy) as leave_policies, (select count(*) from wfo.wfo_holiday_calendar) as holiday_calendars;

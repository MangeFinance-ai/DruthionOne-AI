-- READ-ONLY SNAPSHOT for file 65. Run BEFORE applying. Expected md5 of pg_get_functiondef (the guards in the file): fn_save_leave_type 17209838, fn_submit_my_leave_request a8b528fc, fn_submit_my_leave_request b095ae5f, fn_my_leave_types 6c4b8c0e, fn_my_leave_dashboard 3866931f; decide_leave_request prosrc 6ef295f7.
select p.oid::regprocedure::text as function, md5(pg_get_functiondef(p.oid)) as md5_def, md5(p.prosrc) as md5_body, p.proacl::text as acl
  from pg_proc p where p.oid in (to_regprocedure('wfo.fn_save_leave_type(uuid,jsonb)'), to_regprocedure('wfo.fn_decide_leave_request(uuid,text,integer,text)'), to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid)'),
       to_regprocedure('wfo.fn_submit_my_leave_request(uuid,date,date,text,uuid,text)'), to_regprocedure('wfo.fn_my_leave_types()'), to_regprocedure('wfo.fn_my_leave_dashboard()')) order by 1;
select (select count(*) from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_leave_type' and column_name = 'requires_approval') as must_be_0,
       (select count(*) from wfo.wfo_leave_type) as leave_types, (select count(*) from wfo.wfo_leave_request) as leave_requests;
-- The two overloads of the submit function: does the six-argument one work today? (read only: it reports which interface it checks and whether the function it calls exists.)
select (select count(*) from admin.application_interface where interface_code = 'WFO_LEAVE') as interface_WFO_LEAVE_exists, (select count(*) from pg_proc where proname = 'fn_calculate_working_days') as fn_calculate_working_days_exists;

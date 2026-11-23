-- READ-ONLY VERIFY for file 67. Run AFTER applying. Expected prosrc md5: replace 83c135fd614709aa1ef8f55d9c0b580a, submit 480681957084fac02cb03a993972650e, mine 33f9388d99bef2e79c841d967639976d.
select p.oid::regprocedure::text as function, md5(p.prosrc) as md5_body from pg_proc p where p.oid in (to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb)'), to_regprocedure('wfo.fn_submit_my_timesheet(date)'), to_regprocedure('wfo.fn_my_timesheet(date)')) order by 1;
-- Leave rows on sheets for a type that needs approval and no approved request covers: must be 0 for sheets saved after this file (older drafts are refused at submit).
select count(*) as uncovered_needs_approval_rows from wfo.wfo_timesheet_entry e join wfo.wfo_leave_type lt on lt.leave_type_id = e.leave_type_id
 where e.row_kind = 'leave' and lt.requires_approval and not exists (select 1 from wfo.wfo_leave_request r where r.employee_id = e.employee_id and r.leave_type_id = e.leave_type_id and r.status = 'approved' and e.work_date between r.start_date and r.end_date);
select version, name from supabase_migrations.schema_migrations where version = '20261112279000';

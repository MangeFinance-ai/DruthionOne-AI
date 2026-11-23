-- READ-ONLY SNAPSHOT for file 80. Run BEFORE applying. Expected: both must_be_null columns null, file 73 present, file 80 absent; the counts show what the report will list.
select to_regprocedure('wfo.fn_rpt_compliance(jsonb)') as must_be_null_1, to_regprocedure('wfo.fn_rpt_compliance_core(bigint,text,uuid,jsonb)') as must_be_null_2,
       to_regprocedure('wfo.fn_leave_balance_rows(bigint,integer,uuid,uuid,uuid)') as leave_balance_rows_must_exist;
select exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') as file_73_applied_must_be_true,
       exists (select 1 from supabase_migrations.schema_migrations where version = '20261112292000') as file_80_applied_must_be_false;
select review_status, count(*) from wfo.wfo_employee_document where review_status is not null group by 1 order by 1;
select (select count(*) from wfo.wfo_employee_certification where status) as certifications, (select count(*) from wfo.wfo_employee_certification where status and expiry_date < current_date) as expired,
       (select count(*) from wfo.wfo_task t where t.status in ('open', 'in_progress', 'blocked') and t.due_date < current_date and exists (select 1 from wfo.wfo_lifecycle_task lt where lt.wfo_task_id = t.task_id)) as overdue_lifecycle_tasks;
select journey_type, process_status, count(*) from wfo.wfo_employee_process group by 1, 2 order by 1, 2;

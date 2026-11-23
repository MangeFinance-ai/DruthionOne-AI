-- READ-ONLY SNAPSHOT for file 77. Run BEFORE applying. Expected: every column below null/false (nothing exists yet), file 73 present, and the counts show what the report will have to show.
select to_regprocedure('wfo.fn_rpt_compensation(jsonb)') as must_be_null_1, to_regprocedure('wfo.fn_rpt_compensation_core(bigint,text,uuid,jsonb)') as must_be_null_2,
       to_regprocedure('wfo.fn_rpt_comp_salary_rows(bigint,text,uuid,jsonb,date)') as must_be_null_3, to_regprocedure('wfo.fn_rpt_comp_group(jsonb,text,integer)') as must_be_null_4;
select exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') as file_73_applied_must_be_true,
       exists (select 1 from supabase_migrations.schema_migrations where version = '20261112289000') as file_77_applied_must_be_false;
select (select count(*) from wfo.wfo_employee_compensation where status) as active_compensation_rows, (select count(*) from wfo.wfo_payslip) as payslips,
       (select count(*) from wfo.wfo_payroll_run where status in ('processed', 'paid')) as processed_or_paid_runs, (select count(*) from wfo.wfo_job_pay_band where status) as pay_bands,
       (select count(*) from wfo.wfo_benefit_enrollment) as benefit_rows;
select currency_code, count(*) as compensation_rows from wfo.wfo_employee_compensation where status group by 1 order by 1;

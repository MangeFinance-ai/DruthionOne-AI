-- READ-ONLY SNAPSHOT for file 76. Run BEFORE applying. Both columns must be null (the functions do not exist yet); file 73 must be applied (must_be_true).
select to_regprocedure('wfo.fn_rpt_attendance(jsonb)') as must_be_null_1, to_regprocedure('wfo.fn_rpt_attendance_core(bigint,text,uuid,jsonb)') as must_be_null_2,
       exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') as must_be_true_file_73_applied;

-- READ-ONLY SNAPSHOT for file 78. Run BEFORE applying. Expected: the four must_be_null columns null, file 73 present, file 78 absent; the counts show how complete the demographic fields are.
select to_regprocedure('wfo.fn_rpt_diversity(jsonb)') as must_be_null_1, to_regprocedure('wfo.fn_rpt_diversity_core(bigint,text,uuid,jsonb)') as must_be_null_2,
       to_regprocedure('wfo.fn_rpt_div_rows(bigint,text,uuid,jsonb,date)') as must_be_null_3, to_regprocedure('wfo.fn_rpt_div_chart(text,text,text,text,jsonb,integer,integer,text)') as must_be_null_4;
select exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') as file_73_applied_must_be_true,
       exists (select 1 from supabase_migrations.schema_migrations where version = '20261112290000') as file_78_applied_must_be_false;
select count(*) as personal_rows, count(*) filter (where nullif(btrim(gender), '') is not null) as with_gender, count(*) filter (where date_of_birth is not null) as with_dob,
       count(*) filter (where nullif(btrim(nationality), '') is not null) as with_nationality from wfo.wfo_employee_personal where status;
select gender, count(*) from wfo.wfo_employee_personal group by 1 order by 2 desc;

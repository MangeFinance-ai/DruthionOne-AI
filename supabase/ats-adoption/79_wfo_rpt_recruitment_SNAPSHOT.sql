-- READ-ONLY SNAPSHOT for file 79. Run BEFORE applying. Expected: the four must_be_null columns null, file 73 present, file 79 absent. On 12 Nov 2026 every ATS table below was empty, so the report starts with zeros.
select to_regprocedure('wfo.fn_rpt_recruitment(jsonb)') as must_be_null_1, to_regprocedure('wfo.fn_rpt_recruitment_core(bigint,text,uuid,jsonb)') as must_be_null_2,
       to_regprocedure('wfo.fn_rpt_rec_openings(bigint,text,uuid,jsonb)') as must_be_null_3, to_regprocedure('wfo.fn_rpt_rec_apps(bigint,text,uuid,jsonb,date,date)') as must_be_null_4;
select exists (select 1 from supabase_migrations.schema_migrations where version = '20261112285000') as file_73_applied_must_be_true,
       exists (select 1 from supabase_migrations.schema_migrations where version = '20261112291000') as file_79_applied_must_be_false;
select (select count(*) from wfo.wfo_ats_opening) as openings, (select count(*) from wfo.wfo_ats_application) as applications, (select count(*) from wfo.wfo_ats_offer) as offers, (select count(*) from wfo.wfo_ats_stage_history) as stage_history_rows;
select 'opening' as what, status, count(*) from wfo.wfo_ats_opening group by 2 union all select 'application', status, count(*) from wfo.wfo_ats_application group by 2 union all select 'offer', status, count(*) from wfo.wfo_ats_offer group by 2 order by 1, 2;

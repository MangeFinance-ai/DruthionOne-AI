-- 100_ats_retrieved_jobs_PROPOSED_rollback.sql
-- Inverse of 100: drops the two functions, then ats.retrieved_job and ats.job_source (the queue first: it references the sources).
-- THE SOURCES AND ANY QUEUED JOBS ARE LOST WITH THE TABLES (a NOTICE gives the counts); copy them out first if they matter. Nothing else
-- is touched: 100 changed no audit CHECK, no other table and no other function. A re-run of this file is a no-op.
begin;

do $rb$
declare v_src bigint := 0; v_jobs bigint := 0;
begin
  if to_regclass('ats.job_source') is not null then execute 'select count(*) from ats.job_source' into v_src; end if;
  if to_regclass('ats.retrieved_job') is not null then execute 'select count(*) from ats.retrieved_job' into v_jobs; end if;
  if v_src + v_jobs > 0 then raise notice '100 rollback: dropping % source(s) and % queued job row(s).', v_src, v_jobs; end if;
end $rb$;

drop function if exists ats.fn_stage_retrieved_jobs(uuid,jsonb,text);
drop function if exists ats.fn_retrieval_plan();
drop table if exists ats.retrieved_job;
drop table if exists ats.job_source;

commit;

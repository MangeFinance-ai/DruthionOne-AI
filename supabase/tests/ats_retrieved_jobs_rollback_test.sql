-- TEST ONLY — runs right after rollbacks/100_..._rollback.sql on the 100 scratch DBs (run_all.sh: ${DB}_g6, ${DB}_g6ro): both tables and both
-- functions are gone, and every ats function, privilege, index, relation and the shape of ats.submission equal the pre-100 snapshot
-- (g1_pre.snap100 / priv100 / extra100, ats_g100_pre_snapshot.sql). The audit table is untouched (100 never wrote to it).

-- @test rollback100_objects_equal_pre
do $$
begin
  if to_regclass('ats.job_source') is not null or to_regclass('ats.retrieved_job') is not null then raise exception 'a 100 table is left'; end if;
  if to_regprocedure('ats.fn_retrieval_plan()') is not null or to_regprocedure('ats.fn_stage_retrieved_jobs(uuid,jsonb,text)') is not null then raise exception 'a 100 function is left'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap100) then raise exception 'ats functions differ from pre-100'; end if;
  if (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap100) then raise exception 'audit CHECKs differ from pre-100'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv100 b on a.k = b.k where a.acl is distinct from b.acl) then raise exception 'privileges differ from pre-100'; end if;
  if (g1_pre.idx(), g1_pre.sub(), g1_pre.rels()) is distinct from (select (idx, sub, rels) from g1_pre.extra100) then raise exception 'indexes, relations or ats.submission differ from pre-100'; end if;
end $$;
select 'PASS: rollback100_objects_equal_pre';

-- @test rollback100_audit_rows_untouched
do $$
declare v_snap record;
begin
  if to_regclass('g1_test.audit_snap100') is null then return; end if;   -- ${DB}_g6ro runs no tests, so there is no snapshot to compare
  select * into v_snap from g1_test.audit_snap100;
  if (v_snap.n, v_snap.h) is distinct from
     ((select count(*) from ats.audit_event), (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e)) then
    raise exception 'audit rows changed by the rollback';
  end if;
end $$;
select 'PASS: rollback100_audit_rows_untouched';

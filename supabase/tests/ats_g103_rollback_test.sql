-- TEST ONLY — runs right after rollbacks/103_..._rollback.sql on the 10x scratch databases: fn_schedule_candidate_interview is gone, ats.interview has its old columns and application_id is NOT NULL again, and every ats function, CHECK, privilege, index, relation, column shape and foreign key equals the
-- pre-103 snapshot (g1_pre.snap103 / priv103 / extra103, ats_g103_pre_snapshot.sql).

-- @test rollback103_state_equals_pre
do $$
begin
  if to_regprocedure('ats.fn_schedule_candidate_interview(uuid,text,text,text,timestamptz,timestamptz,text,text,jsonb,uuid,uuid)') is not null or exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'candidate_id' and not attisdropped) then raise exception 'a 103 object is left'; end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap103) then raise exception 'ats functions differ from pre-103'; end if;
  if (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap103) then raise exception 'audit CHECKs differ from pre-103'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv103 b on a.k = b.k where a.acl is distinct from b.acl) then raise exception 'privileges differ from pre-103'; end if;
  if (g1_pre.idx(), g1_pre.sub(), g1_pre.rels(), g1_pre.cols(), g1_pre.fks()) is distinct from (select (idx, sub, rels, cols, fks) from g1_pre.extra103) then raise exception 'indexes, relations, columns or foreign keys differ from pre-103'; end if;
end $$;
select 'PASS: rollback103_state_equals_pre';

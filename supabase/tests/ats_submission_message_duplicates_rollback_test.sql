-- TEST ONLY — runs right after rollbacks/98_..._rollback.sql on the 97/98 scratch DBs (run_all.sh):
--   ${DB}_g5   (SUBMISSION_MESSAGE_SET audit rows exist): the action CHECK is STILL the 98 superset, every audit row
--               unchanged (g1_test.audit_snap98, end of the 98 test).
--   ${DB}_g5ro (no 98 audit rows): the audit CHECKs equal the pre-98 snapshot exactly (the 97 text).
-- Both: the two functions, three constraints and three columns gone; every ats function, privilege, index and the
-- shape of ats.submission equal the pre-98 snapshot (g1_pre.snap98 / priv98 / extra98, ats_g98_pre_snapshot.sql).

-- @test rollback98_objects_equal_pre
do $$
begin
  if to_regprocedure('ats.fn_set_submission_message(uuid,integer,text[],text,text)') is not null
     or to_regprocedure('ats.fn_check_submission_duplicates(uuid,uuid)') is not null then raise exception 'a 98 function is left'; end if;
  if exists (select 1 from pg_attribute where attrelid = 'ats.submission'::regclass and attname in ('cc_emails','subject','cover_letter') and not attisdropped) then
    raise exception 'a 98 column is left';
  end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap98) then raise exception 'ats functions differ from pre-98'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv98 b on a.k = b.k where a.acl is distinct from b.acl) then
    raise exception 'privileges differ from pre-98';
  end if;
  if (g1_pre.idx(), g1_pre.sub()) is distinct from (select (idx, sub) from g1_pre.extra98) then raise exception 'indexes or ats.submission differ from pre-98'; end if;
end $$;
select 'PASS: rollback98_objects_equal_pre';

-- @test rollback98_audit_check_and_rows
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event where action = 'SUBMISSION_MESSAGE_SET');
  v_snap record;
begin
  if v_rows > 0 then
    if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
       not like '%''HANDOFF_RECORDED''::text, ''SUBMISSION_MESSAGE_SET''::text])))' then
      raise exception 'rows present but the action CHECK was narrowed';
    end if;
    select * into v_snap from g1_test.audit_snap98;
    if (v_snap.n, v_snap.h) is distinct from
       ((select count(*) from ats.audit_event), (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e)) then
      raise exception 'audit rows changed by the rollback';
    end if;
  elsif (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap98) then
    raise exception 'audit CHECKs are not the pre-98 (97) text';
  end if;
end $$;
select 'PASS: rollback98_audit_check_and_rows';

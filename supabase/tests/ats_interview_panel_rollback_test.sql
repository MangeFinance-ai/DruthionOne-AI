-- TEST ONLY — runs right after rollbacks/94_..._rollback.sql on the 94 scratch DBs (run_all.sh):
--   ${DB}_g2   (INTERVIEW_PANEL_SET audit rows exist): the audit action CHECK STAYS the 94 superset, every audit row unchanged
--              (g1_test.audit_snap94).
--   ${DB}_g2ro (no 94 audit rows): the audit CHECKs equal the pre-94 snapshot exactly (the 99 text).
-- Both: fn_set_interview_panel and ats.interview_panelist gone, fn_submit_scorecard is the 74 body (md5), every ats function /
-- privilege equals the pre-94 snapshot (g1_pre.snap94 / g1_pre.priv94, ats_g94_pre_snapshot.sql).

-- @test rollback94_objects_functions_and_privileges_equal_pre
do $$
begin
  if to_regprocedure('ats.fn_set_interview_panel(uuid,integer,uuid[])') is not null then raise exception 'panel function left'; end if;
  if to_regclass('ats.interview_panelist') is not null then raise exception 'panel table left'; end if;
  if md5(pg_get_functiondef('ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric)'::regprocedure)) <> '67a1b31ac3f569cbe7b2820d8e92a062' then
    raise exception 'fn_submit_scorecard is not the 74 body';
  end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap94) then raise exception 'ats functions differ from pre-94'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv94 b on a.k = b.k where a.acl is distinct from b.acl) then
    raise exception 'privileges differ from pre-94';
  end if;
end $$;
select 'PASS: rollback94_objects_functions_and_privileges_equal_pre';

-- @test rollback94_audit_check_and_rows
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event where action = 'INTERVIEW_PANEL_SET');
  v_snap record;
begin
  if v_rows > 0 then
    if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
       not like '%''SUBMISSION_WITHDRAWN''::text, ''INTERVIEW_PANEL_SET''::text])))' then
      raise exception 'rows present but the audit action CHECK was narrowed';
    end if;
    select * into v_snap from g1_test.audit_snap94;
    if (v_snap.n, v_snap.h) is distinct from
       ((select count(*) from ats.audit_event), (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e)) then
      raise exception 'audit rows changed by the rollback';
    end if;
  elsif (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap94) then
    raise exception 'audit CHECKs are not the pre-94 (99) text';
  end if;
end $$;
select 'PASS: rollback94_audit_check_and_rows';

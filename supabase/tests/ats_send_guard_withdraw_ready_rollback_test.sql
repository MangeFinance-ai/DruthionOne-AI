-- TEST ONLY — runs right after rollbacks/99_..._rollback.sql on the 99 scratch DBs (run_all.sh):
--   ${DB}_g99   (SUBMISSION_WITHDRAWN audit rows exist): audit CHECKs STILL the 99 supersets, every audit row unchanged
--               (g1_test.audit_snap99).
--   ${DB}_g99ro (no 99 audit rows): audit CHECKs equal the pre-99 snapshot exactly (the 92 text).
-- Both: fn_withdraw_ready_submission gone, fn_send_submission is the 74 body (md5), every ats function / privilege
-- equals the pre-99 snapshot (g1_pre.snap99 / g1_pre.priv99, ats_g99_pre_snapshot.sql).

-- @test rollback99_functions_and_privileges_equal_pre
do $$
begin
  if to_regprocedure('ats.fn_withdraw_ready_submission(uuid,integer,text)') is not null then raise exception 'withdraw function left'; end if;
  if md5(pg_get_functiondef('ats.fn_send_submission(uuid,integer,uuid)'::regprocedure)) <> '7446b3b9851711e9848d29d5ad772933' then
    raise exception 'fn_send_submission is not the 74 body';
  end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap99) then raise exception 'ats functions differ from pre-99'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv99 b on a.k = b.k where a.acl is distinct from b.acl) then
    raise exception 'privileges differ from pre-99';
  end if;
end $$;
select 'PASS: rollback99_functions_and_privileges_equal_pre';

-- @test rollback99_audit_checks_and_rows
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event where entity_type = 'SUBMISSION' or action = 'SUBMISSION_WITHDRAWN');
  v_snap record;
begin
  if v_rows > 0 then
    if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
       not like '%''QUOTA_RELEASED''::text, ''SUBMISSION_WITHDRAWN''::text])))' then
      raise exception 'rows present but the audit CHECKs were narrowed';
    end if;
    select * into v_snap from g1_test.audit_snap99;
    if (v_snap.n, v_snap.h) is distinct from
       ((select count(*) from ats.audit_event), (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e)) then
      raise exception 'audit rows changed by the rollback';
    end if;
  elsif (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap99) then
    raise exception 'audit CHECKs are not the pre-99 (92) text';
  end if;
end $$;
select 'PASS: rollback99_audit_checks_and_rows';

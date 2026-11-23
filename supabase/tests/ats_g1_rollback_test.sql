-- TEST ONLY — runs right after the four Gate 1 rollbacks (93, 92, 91, 90, in that order), on two scratch DBs (run_all.sh):
--   ${DB}_g1   (91/92 audit rows exist): every 90-93 object is gone and functions, candidate triggers, ats.interview
--              (columns, constraints, ACLs, policies) and the mfin.vendor ACL equal the pre-90 snapshot; the audit
--              CHECKs are STILL the 92 supersets (rows use the values) and every audit row is byte-for-byte the row
--              recorded at the end of the tests (g1_test.audit_snap).
--   ${DB}_g1ro (no 91/92 audit rows): the same, and the audit CHECKs equal the pre-90 snapshot exactly (the 79 text).
-- The pre-90 snapshot is g1_pre.snap (ats_g1_pre_snapshot.sql).

-- @test rollback_g1_objects_gone_state_equals_pre
do $$
declare v_n int; pre g1_pre.snap%rowtype; cur record;
begin
  select count(*) into v_n from pg_proc where pronamespace = 'ats'::regnamespace
     and proname in ('fn_list_vendors','fn_cancel_interview','fn_reschedule_interview','fn_revoke_rtr','fn_release_quota','tg_candidate_identity_freeze');
  if v_n <> 0 then raise exception '% Gate 1 function(s) left after the rollbacks', v_n; end if;
  if exists (select 1 from pg_trigger where tgrelid = 'ats.candidate'::regclass and tgname = 'candidate_identity_freeze') then
    raise exception 'trigger candidate_identity_freeze left';
  end if;
  if exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'cancel_reason' and not attisdropped)
     or exists (select 1 from pg_constraint where conrelid = 'ats.interview'::regclass and conname = 'interview_cancel_reason_length_check') then
    raise exception 'ats.interview.cancel_reason or its CHECK left';
  end if;
  select * into pre from g1_pre.snap;
  select * into cur from g1_pre.state();
  if cur.fns is distinct from pre.fns then raise exception 'ats functions differ from the pre-90 state'; end if;
  if cur.trg is distinct from pre.trg then raise exception 'ats.candidate triggers differ from the pre-90 state: %', cur.trg; end if;
  if cur.iv is distinct from pre.iv then raise exception 'ats.interview columns/constraints/ACL/policies differ from the pre-90 state'; end if;
  if cur.vendor is distinct from pre.vendor then raise exception 'mfin.vendor ACL differs from the pre-90 state: %', cur.vendor; end if;
  -- the 79 objects the Gate 1 functions lean on are still there
  if to_regprocedure('ats.fn_guard_79(text[],text)') is null or to_regprocedure('ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric)') is null then
    raise exception 'a pre-90 function was dropped';
  end if;
end $$;
select 'PASS: rollback_g1_objects_gone_state_equals_pre';

-- @test rollback_g1_audit_checks_and_rows
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event
                     where entity_type = 'RTR_AUTHORIZATION'
                        or action in ('INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED'));
  v_et text := (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check');
  v_ac text := (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check');
  v_snap record;
begin
  if v_rows > 0 then
    if v_et not like '%''VENDOR_METRIC_POINT''::text, ''RTR_AUTHORIZATION''::text])))'
       or v_ac not like '%''VENDOR_METRIC_RECORDED''::text, ''INTERVIEW_CANCELLED''::text, ''INTERVIEW_RESCHEDULED''::text, ''RTR_REVOKED''::text, ''QUOTA_RELEASED''::text])))' then
      raise exception 'rows present but the audit CHECKs were narrowed: % / %', v_et, v_ac;
    end if;
    if to_regclass('g1_test.audit_snap') is null then raise exception 'g1_test.audit_snap missing'; end if;
    select * into v_snap from g1_test.audit_snap;
    if (v_snap.n, v_snap.h) is distinct from
       ((select count(*) from ats.audit_event), (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e)) then
      raise exception 'audit rows changed by the rollbacks';
    end if;
  else
    if (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap) then
      raise exception 'audit CHECKs are not the pre-90 text: % / %', v_et, v_ac;
    end if;
    if v_ac not like '%''VENDOR_METRIC_RECORDED''::text])))' or v_et not like '%''VENDOR_METRIC_POINT''::text])))' then
      raise exception 'audit CHECKs are not the 79 text: % / %', v_et, v_ac;
    end if;
  end if;
end $$;
select 'PASS: rollback_g1_audit_checks_and_rows';

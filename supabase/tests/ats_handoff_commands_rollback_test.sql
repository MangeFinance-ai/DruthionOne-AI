-- TEST ONLY — runs right after rollbacks/97_..._rollback.sql on the 97/98 scratch DBs (run_all.sh):
--   ${DB}_g5   (HANDOFF_* audit rows exist; 98's rollback ran first and kept the 98 action CHECK because
--               SUBMISSION_MESSAGE_SET rows exist): the audit CHECKs still carry APPLICATION / HANDOFF_*, every audit row
--               unchanged (g1_test.audit_snap98, taken at the end of the 98 test), the handoff data still in place.
--   ${DB}_g5ro (no 97/98 audit rows): the audit CHECKs equal the pre-97 snapshot exactly (the 96 text).
-- Both: the three functions and the two unique indexes gone; every ats function, privilege, index and the shape of
-- ats.submission equal the pre-97 snapshot (g1_pre.snap97 / priv97 / extra97, ats_g97_pre_snapshot.sql).

-- @test rollback97_objects_equal_pre
do $$
begin
  if to_regprocedure('ats.fn_get_handoff_prefill(uuid)') is not null or to_regprocedure('ats.fn_authorize_handoff(uuid,integer)') is not null
     or to_regprocedure('ats.fn_record_handoff(uuid,integer,uuid)') is not null then raise exception 'a 97 function is left'; end if;
  if to_regclass('ats.candidate_application_wfo_employee_uidx') is not null or to_regclass('ats.candidate_wfo_employee_uidx') is not null then
    raise exception 'a 97 index is left';
  end if;
  if (select fns from g1_pre.state()) is distinct from (select fns from g1_pre.snap97) then raise exception 'ats functions differ from pre-97'; end if;
  if exists (select 1 from g1_pre.priv() a full join g1_pre.priv97 b on a.k = b.k where a.acl is distinct from b.acl) then
    raise exception 'privileges differ from pre-97';
  end if;
  if (g1_pre.idx(), g1_pre.sub()) is distinct from (select (idx, sub) from g1_pre.extra97) then raise exception 'indexes or ats.submission differ from pre-97'; end if;
end $$;
select 'PASS: rollback97_objects_equal_pre';

-- @test rollback97_audit_checks_rows_and_data
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event where entity_type = 'APPLICATION' or action in ('HANDOFF_AUTHORIZED','HANDOFF_RECORDED'));
  v_snap record;
begin
  if v_rows > 0 then
    if (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check')
         not like '%''APPLICATION''::text])))'
       or (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check')
         not like '%''HANDOFF_AUTHORIZED''::text, ''HANDOFF_RECORDED''::text%' then
      raise exception 'rows present but the audit CHECKs were narrowed';
    end if;
    select * into v_snap from g1_test.audit_snap98;
    if (v_snap.n, v_snap.h) is distinct from
       ((select count(*) from ats.audit_event), (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e)) then
      raise exception 'audit rows changed by the rollback';
    end if;
    if (select (wfo_employee_id, current_stage, handoff_authorized_at is not null) from ats.candidate_application where id = (select id from g1_test.ids where k = 'h97app'))
       is distinct from ('0000000a-0000-0000-0000-0000000009e1'::uuid, 'MOVED_TO_ONBOARDING'::text, true) then
      raise exception 'handoff data was changed by the rollback';
    end if;
  elsif (select checks from g1_pre.state()) is distinct from (select checks from g1_pre.snap97) then
    raise exception 'audit CHECKs are not the pre-97 (96) text';
  end if;
end $$;
select 'PASS: rollback97_audit_checks_rows_and_data';

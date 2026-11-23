-- TEST ONLY — runs right after rollbacks/79_ats_write_paths_PROPOSED_rollback.sql, on two scratch DBs (run_all.sh):
--   main DB  (79 audit rows exist): every 79 function is gone, both audit CHECKs are still the 79 superset, and the
--            79 audit rows are byte-for-byte the rows recorded by ats_write_paths_test.sql (ats_test.rows79).
--   _ro DB   (no 79 audit rows):    every 79 function is gone and both audit CHECKs are exactly the 74 text.
-- In both, 78's fn_can_see_rates is still present (79's rollback does not touch 78).

-- @test rollback_79_functions_gone
do $$
declare v_n int;
begin
  select count(*) into v_n from pg_catalog.pg_proc
   where pronamespace = 'ats'::regnamespace
     and proname in ('fn_create_assessment','fn_set_assessment_status','fn_record_response','fn_record_screening_evidence',
                     'fn_request_rating_improvement','fn_advance_rating_request','fn_sla_state','fn_start_sla_clock',
                     'fn_pause_sla_clock','fn_resume_sla_clock','fn_complete_sla_clock','fn_read_sla_clocks',
                     'fn_record_vendor_metric','fn_guard_79','fn_lock_interview_79','fn_can_see_rates_79',
                     'fn_sla_interface_79','fn_sla_command_79');
  if v_n <> 0 then raise exception '% 79 function(s) left after rollback', v_n; end if;
  if to_regprocedure('ats.fn_can_see_rates()') is null then raise exception '78 fn_can_see_rates was dropped'; end if;
end $$;
select 'PASS: rollback_79_functions_gone';

-- @test rollback_79_audit_checks
do $$
declare
  v_rows bigint := (select count(*) from ats.audit_event
                     where entity_type not in ('OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA')
                        or action not in ('OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED'));
  v_et text := (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check');
  v_ac text := (select pg_get_constraintdef(oid) from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check');
  v_snap record;
begin
  if v_rows > 0 then
    if v_et not like '%''VENDOR_QUOTA''::text, ''INTERVIEW_ASSESSMENT''::text%''VENDOR_METRIC_POINT''::text])))'
       or v_ac not like '%''QUOTA_CONSUMED''::text, ''ASSESSMENT_CREATED''::text%''VENDOR_METRIC_RECORDED''::text])))' then
      raise exception 'rows present but the audit CHECKs were narrowed: % / %', v_et, v_ac;
    end if;
    if to_regclass('ats_test.rows79') is null then raise exception 'ats_test.rows79 snapshot missing'; end if;
    select * into v_snap from ats_test.rows79;
    if (v_snap.n, v_snap.h) is distinct from
       ((select count(*) from ats.audit_event e where e.entity_type not in ('OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA')),
        (select md5(string_agg(to_jsonb(e)::text, ',' order by id)) from ats.audit_event e
          where e.entity_type not in ('OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA'))) then
      raise exception '79 audit rows changed by the rollback';
    end if;
  else
    if v_et is distinct from 'CHECK ((entity_type = ANY (ARRAY[''OFFER''::text, ''INTERVIEW''::text, ''INTERVIEW_SCORECARD''::text, ''VENDOR_QUOTA''::text])))' then
      raise exception 'entity_type CHECK is not the 74 text: %', v_et;
    end if;
    if v_ac is distinct from 'CHECK ((action = ANY (ARRAY[''OFFER_CREATED''::text, ''OFFER_SUBMITTED_FOR_APPROVAL''::text, ''OFFER_DECIDED''::text, ''INTERVIEW_COMPLETED''::text, ''SCORECARD_SUBMITTED''::text, ''QUOTA_CONSUMED''::text])))' then
      raise exception 'action CHECK is not the 74 text: %', v_ac;
    end if;
  end if;
end $$;
select 'PASS: rollback_79_audit_checks';

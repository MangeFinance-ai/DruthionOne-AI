-- READ-ONLY assertions for 96_ats_sla_out_of_79_PROPOSED.sql (DESTRUCTIVE file; run after it). Raises on the first failure.
-- The "gone" checks look objects up by NAME in the catalogs, so a mistyped signature cannot make them pass silently; the
-- "still there" checks use to_regprocedure and a missing one raises.
do $$
declare
  v_n bigint;
  v_et text; v_ac text;
  v_sig text;
begin
  -- 1 nothing SLA is left: no function whose name mentions sla, no table, no policy, no index.
  if exists (select 1 from pg_proc where pronamespace = 'ats'::regnamespace and (proname ~* 'sla' or prosrc ~* 'sla_clock')) then
    raise exception 'FAIL: an SLA function is still in schema ats';
  end if;
  if exists (select 1 from pg_class where relnamespace = 'ats'::regnamespace and relname ~* 'sla') then raise exception 'FAIL: an SLA relation is still in schema ats'; end if;
  if exists (select 1 from pg_policy p join pg_class c on c.oid = p.polrelid where c.relnamespace = 'ats'::regnamespace and p.polname ~* 'sla') then
    raise exception 'FAIL: an SLA policy is still in schema ats';
  end if;

  -- 2 the rest of 79 (and everything before it) is untouched: these must all exist (a mistyped one raises).
  foreach v_sig in array array[
    'ats.fn_guard_79(text[],text)', 'ats.fn_lock_interview_79(bigint,uuid)', 'ats.fn_can_see_rates_79()',
    'ats.fn_create_assessment(uuid,text,text,text,integer)', 'ats.fn_set_assessment_status(uuid,integer,text)',
    'ats.fn_record_response(uuid,uuid,uuid,text,numeric,jsonb)', 'ats.fn_record_screening_evidence(uuid,text,text,text)',
    'ats.fn_request_rating_improvement(uuid,numeric)', 'ats.fn_advance_rating_request(uuid,integer,text,text)',
    'ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text)', 'ats.fn_set_interview_panel(uuid,integer,uuid[])'] loop
    if to_regprocedure(v_sig) is null then raise exception 'FAIL: % is missing', v_sig; end if;
  end loop;

  -- 3 audit CHECKs: audit rows are never deleted, so the CHECKs may drop an SLA value only when no row uses it.
  select count(*) into v_n from ats.audit_event
   where entity_type = 'SLA_CLOCK' or action in ('SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED','SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED');
  select pg_get_constraintdef(oid) into v_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if v_n = 0 then
    if v_et like '%SLA_CLOCK%' or v_ac like '%SLA_CLOCK%' then raise exception 'FAIL: no audit row uses an SLA value but a CHECK still lists one'; end if;
    if v_et not like '%''VENDOR_METRIC_POINT''::text, ''RTR_AUTHORIZATION''::text, ''SUBMISSION''::text])))'
       or v_ac not like '%''RATING_REQUEST_ADVANCED''::text, ''VENDOR_METRIC_RECORDED''::text, ''INTERVIEW_CANCELLED''::text%''INTERVIEW_PANEL_SET''::text])))' then
      raise exception 'FAIL: the audit CHECKs are not the 96 text';
    end if;
  elsif v_et not like '%''SLA_CLOCK''::text%' or v_ac not like '%''SLA_CLOCK_STARTED''::text%' then
    raise exception 'FAIL: % audit row(s) use an SLA value but a CHECK was narrowed', v_n;
  end if;
end $$;
select 'ats_sla_out_of_79 verify OK';

-- 97_ats_handoff_commands_PROPOSED_rollback.sql
-- Inverse of 97. Refused while 98 is installed (run 98's rollback first; nothing is changed). ALWAYS drops
-- ats.fn_get_handoff_prefill, ats.fn_authorize_handoff, ats.fn_record_handoff and the two partial unique indexes
-- candidate_application_wfo_employee_uidx / candidate_wfo_employee_uidx.
-- DATA STAYS: offer_accepted_at, handoff_authorized_at/by and wfo_employee_id on applications, wfo_employee_id on
-- candidates, MOVED_TO_ONBOARDING stages and their stage_history rows are core columns and rows; they are left as
-- they are. Without the indexes, one employee could again be linked to two applications by a direct write.
-- The two ats.audit_event CHECKs:
--   * exactly the 97 text and no audit row uses APPLICATION / HANDOFF_AUTHORIZED / HANDOFF_RECORDED -> restored to
--     the exact 96 text;
--   * otherwise KEPT as they are on purpose, with a NOTICE (audit rows are never deleted). 97 re-applies over its own
--     text; it cannot re-apply over any other text (for example 98's, kept by 98's rollback when 98 rows exist).
-- A re-run of this file is a no-op.
begin;

create function pg_temp.ats97_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats97_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
declare
  v_et96 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_et97 text[] := array['APPLICATION'];
  v_ac96 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_ac97 text[] := array['HANDOFF_AUTHORIZED','HANDOFF_RECORDED'];
  v_cur_et text; v_cur_ac text; v_n bigint;
begin
  if to_regclass('ats.audit_event') is null then
    raise exception '97 rollback: ats.audit_event missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_set_submission_message(uuid,integer,text[],text,text)') is not null
     or to_regprocedure('ats.fn_check_submission_duplicates(uuid,uuid)') is not null then
    raise exception '97 rollback: 98 is still installed; run 98''s rollback first. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event where entity_type = any (v_et97) or action = any (v_ac97);
  if v_cur_et is distinct from pg_temp.ats97_check_text('entity_type', v_et96 || v_et97)
     or v_cur_ac is distinct from pg_temp.ats97_check_text('action', v_ac96 || v_ac97) then
    if v_cur_et is distinct from pg_temp.ats97_check_text('entity_type', v_et96)
       or v_cur_ac is distinct from pg_temp.ats97_check_text('action', v_ac96) then
      raise notice '97 rollback: the audit CHECKs are not exactly the 97 text; left as they are.';
    end if;
  elsif v_n > 0 then
    raise notice '97 rollback: % audit_event row(s) use a 97 entity_type/action; the audit CHECKs stay widened on purpose (rows are never deleted).', v_n;
  else
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                   pg_temp.ats97_array_sql(v_et96));
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats97_array_sql(v_ac96));
  end if;
end $rb$;

drop function if exists ats.fn_record_handoff(uuid,integer,uuid);
drop function if exists ats.fn_authorize_handoff(uuid,integer);
drop function if exists ats.fn_get_handoff_prefill(uuid);
drop index if exists ats.candidate_application_wfo_employee_uidx;
drop index if exists ats.candidate_wfo_employee_uidx;

commit;

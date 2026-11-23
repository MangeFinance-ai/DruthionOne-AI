-- 92_ats_rtr_revoke_quota_release_PROPOSED_rollback.sql
-- Inverse of 92. ALWAYS drops the two functions. The two ats.audit_event CHECKs:
--   * both are exactly the 92 text and no audit row uses a 92 entity_type/action -> restored to the exact pre-92
--     text (entity_type = 79's list; action = 79's list + 91's two);
--   * otherwise they are KEPT as they are on purpose, with a NOTICE (audit rows are never deleted; a narrower CHECK
--     cannot be added while rows use the values). Re-applying 92 afterwards is idempotent.
-- Data written by the commands stays: revoked RTRs remain revoked (revoked_at / revoked_reason are core columns),
-- released quota counts remain released. Run this before 91's rollback. A re-run of this file is a no-op.
begin;

create function pg_temp.ats92_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats92_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
declare
  v_et79 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT'];
  v_et92 text[] := array['RTR_AUTHORIZATION'];
  v_ac91 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED'];
  v_ac92 text[] := array['RTR_REVOKED','QUOTA_RELEASED'];
  v_cur_et text; v_cur_ac text;
  v_n bigint;
begin
  if to_regclass('ats.audit_event') is null then
    raise exception '92 rollback: ats.audit_event missing. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event where entity_type = any (v_et92) or action = any (v_ac92);
  if v_cur_et is distinct from pg_temp.ats92_check_text('entity_type', v_et79 || v_et92)
     or v_cur_ac is distinct from pg_temp.ats92_check_text('action', v_ac91 || v_ac92) then
    if v_cur_et is distinct from pg_temp.ats92_check_text('entity_type', v_et79)
       or v_cur_ac is distinct from pg_temp.ats92_check_text('action', v_ac91) then
      raise notice '92 rollback: the audit CHECKs are not exactly the 92 text; left as they are.';
    end if;
  elsif v_n > 0 then
    raise notice '92 rollback: % audit_event row(s) use a 92 entity_type/action; the audit CHECKs stay widened on purpose (rows are never deleted). Re-applying 92 is idempotent.', v_n;
  else
    alter table ats.audit_event drop constraint audit_event_entity_type_check;
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                   pg_temp.ats92_array_sql(v_et79));
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats92_array_sql(v_ac91));
  end if;
end $rb$;

drop function if exists ats.fn_revoke_rtr(uuid,text);
drop function if exists ats.fn_release_quota(uuid,uuid,integer,text);

commit;

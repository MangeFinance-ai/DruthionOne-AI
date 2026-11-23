-- 91_ats_interview_cancel_reschedule_PROPOSED_rollback.sql
-- Inverse of 91. ALWAYS drops the two functions, then interview_cancel_reason_length_check and
-- ats.interview.cancel_reason. STORED CANCEL REASONS ARE LOST with the column (a NOTICE gives the count); copy them
-- out first if they matter. Interview rows themselves (including CANCELLED ones) are left as they are.
-- audit_event_action_check:
--   * exactly the 91 text and no audit row uses a 91 action -> restored to the exact 79 text;
--   * otherwise KEPT as it is on purpose, with a NOTICE (rows are never deleted; a narrower CHECK cannot be added
--     while rows use the values; and if 92 is still installed the text is 92's to narrow first).
-- Run 92's rollback before this one. Re-applying 91 afterwards is idempotent. A re-run of this file is a no-op.
begin;

create function pg_temp.ats91_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats91_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
declare
  v_ac79 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED'];
  v_ac91 text[] := array['INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED'];
  v_cur text;
  v_n bigint;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.interview') is null then
    raise exception '91 rollback: ats.audit_event or ats.interview missing. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event where action = any (v_ac91);
  if v_cur is distinct from pg_temp.ats91_check_text('action', v_ac79 || v_ac91) then
    if v_cur is distinct from pg_temp.ats91_check_text('action', v_ac79) then
      raise notice '91 rollback: audit_event_action_check is not exactly the 91 text (a later migration widened it, roll that back first); left as it is.';
    end if;
  elsif v_n > 0 then
    raise notice '91 rollback: % audit_event row(s) use a 91 action; audit_event_action_check stays widened on purpose (rows are never deleted). Re-applying 91 is idempotent.', v_n;
  else
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats91_array_sql(v_ac79));
  end if;

  if exists (select 1 from pg_attribute where attrelid = 'ats.interview'::regclass and attname = 'cancel_reason' and not attisdropped) then
    execute 'select count(*) from ats.interview where cancel_reason is not null' into v_n;
    if v_n > 0 then raise notice '91 rollback: dropping ats.interview.cancel_reason loses % stored cancel reason(s).', v_n; end if;
  end if;
end $rb$;

drop function if exists ats.fn_cancel_interview(uuid,integer,text);
drop function if exists ats.fn_reschedule_interview(uuid,integer,timestamptz,timestamptz,text,text);
alter table ats.interview drop constraint if exists interview_cancel_reason_length_check;
alter table ats.interview drop column if exists cancel_reason;

commit;

-- 98_ats_submission_message_duplicates_PROPOSED_rollback.sql
-- Inverse of 98. ALWAYS drops ats.fn_set_submission_message and ats.fn_check_submission_duplicates, then the three
-- CHECK constraints and the three columns ats.submission.cc_emails / subject / cover_letter (their column SELECT
-- grant goes with them). STORED MESSAGES ARE LOST with the columns (a NOTICE gives the count); copy them out first
-- if they matter. Submission rows are otherwise left as they are. (Same choice as 91's rollback for cancel_reason.)
-- audit_event_action_check:
--   * exactly the 98 text and no audit row uses SUBMISSION_MESSAGE_SET -> restored to the exact 97 text;
--   * otherwise KEPT as it is on purpose, with a NOTICE (audit rows are never deleted). While it stays widened, 97
--     cannot be re-applied after its own rollback (97's preflight wants the 96 or 97 text) — 98 itself re-applies.
-- Run this before 97's rollback (97's rollback refuses while 98 is installed). A re-run of this file is a no-op.
begin;

create function pg_temp.ats98_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats98_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
declare
  v_ac97 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET',
                         'HANDOFF_AUTHORIZED','HANDOFF_RECORDED'];
  v_ac98 text[] := array['SUBMISSION_MESSAGE_SET'];
  v_cur_ac text; v_n bigint;
begin
  if to_regclass('ats.audit_event') is null or to_regclass('ats.submission') is null then
    raise exception '98 rollback: ats.audit_event or ats.submission missing. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint
   where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event where action = any (v_ac98);
  if v_cur_ac is distinct from pg_temp.ats98_check_text('action', v_ac97 || v_ac98) then
    if v_cur_ac is distinct from pg_temp.ats98_check_text('action', v_ac97) then
      raise notice '98 rollback: audit_event_action_check is not exactly the 98 text; left as it is.';
    end if;
  elsif v_n > 0 then
    raise notice '98 rollback: % audit_event row(s) use SUBMISSION_MESSAGE_SET; the action CHECK stays widened on purpose (rows are never deleted). 97 cannot be re-applied after its rollback while it does.', v_n;
  else
    alter table ats.audit_event drop constraint audit_event_action_check;
    execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                   pg_temp.ats98_array_sql(v_ac97));
  end if;

  if exists (select 1 from pg_attribute where attrelid = 'ats.submission'::regclass and attname = 'cc_emails' and not attisdropped)
     and exists (select 1 from pg_attribute where attrelid = 'ats.submission'::regclass and attname = 'subject' and not attisdropped)
     and exists (select 1 from pg_attribute where attrelid = 'ats.submission'::regclass and attname = 'cover_letter' and not attisdropped) then
    execute 'select count(*) from ats.submission where cardinality(cc_emails) > 0 or subject is not null or cover_letter is not null' into v_n;
    if v_n > 0 then raise notice '98 rollback: dropping the message columns loses the stored message of % submission(s).', v_n; end if;
  end if;
end $rb$;

drop function if exists ats.fn_set_submission_message(uuid,integer,text[],text,text);
drop function if exists ats.fn_check_submission_duplicates(uuid,uuid);
alter table ats.submission drop constraint if exists submission_cc_emails_count_check;
alter table ats.submission drop constraint if exists submission_subject_length_check;
alter table ats.submission drop constraint if exists submission_cover_letter_length_check;
alter table ats.submission drop column if exists cc_emails;
alter table ats.submission drop column if exists subject;
alter table ats.submission drop column if exists cover_letter;

commit;

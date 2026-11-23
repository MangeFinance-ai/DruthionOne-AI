-- Druthion ATS: take SLA clocks OUT of migration 79 (schema `ats`). APPLIED live 2026-11-16 (project ftvphmlllttgtpmmgzvp); file name keeps _PROPOSED so the harness paths stay stable.
--
-- ############################################################################################################
-- ##  DESTRUCTIVE.  This file DROPS the table ats.sla_clock (with every row in it) and eight SLA functions.  ##
-- ##  The owner confirms before it is applied. It refuses to run while ats.sla_clock holds any row, unless  ##
-- ##  the session first says so:   select set_config('ats.confirm_drop_sla_clock', 'yes', false);          ##
-- ############################################################################################################
--
-- Why: SLA tracking is ON HOLD (nothing in the ATS UI reads or writes it; the dashboard says "SLA tracking is on hold").
-- Follows 94_ats_interview_panel_PROPOSED.sql (REQUIRED first: this file edits the audit action list as 94 left it).
-- 73-79 and 90-95 and 99 are never edited. What this file does, in one transaction:
--   a. Preflight (55000 ATS96_PRECONDITION): the audit CHECKs are exactly the 94 text or already the 96 text; no object other
--      than the eight SLA functions depends on them or on ats.sla_clock (pg_depend); and, if ats.sla_clock has rows, the
--      confirmation above was given (otherwise nothing is changed).
--   b. DROP FUNCTION ats.fn_pause_sla_clock(uuid,integer), fn_resume_sla_clock(uuid,integer), fn_complete_sla_clock(uuid,integer),
--      fn_sla_command_79(uuid,integer,text), fn_start_sla_clock(text,uuid,timestamptz,timestamptz), fn_read_sla_clocks(text,uuid[]),
--      fn_sla_state(timestamptz x5), fn_sla_interface_79(text). The other 79 functions (assessments, responses, screening evidence,
--      rating requests, vendor metrics, fn_guard_79, fn_lock_interview_79, fn_can_see_rates_79) are NOT touched.
--   c. DROP TABLE ats.sla_clock (its policies, index and constraints go with it; nothing references it).
--   d. Audit CHECKs: entity_type loses SLA_CLOCK; action loses SLA_CLOCK_STARTED/PAUSED/RESUMED/COMPLETED -- but ONLY when no
--      ats.audit_event row uses one of those values. Audit rows are NEVER deleted: if any exist, both CHECKs stay exactly as
--      they are (a NOTICE says so) and the SLA functions/table are still removed.
--   No other table, column, policy, grant or function changes. 79's own VERIFY and tests describe the SLA functions: they are
--   HISTORICAL once 96 is applied (run them before it). Do NOT re-apply 79 after 96 (it would recreate the SLA functions without
--   their table); use 96's rollback instead.
--
-- OWNER DECISIONS FLAGGED (see the report):
--   * Dropping the table loses every SLA clock row for good. The rollback recreates an EMPTY table, not the data.
--   * 79's rollback (always drops the SLA functions with `drop function if exists`) keeps working after 96.
--   * The core migration (20261113224424) created ats.sla_clock and is not edited: this file removes it with a new migration.
-- Rollback (rollbacks/96_...): recreates ats.sla_clock exactly as the core migration made it (columns, constraints, index, RLS,
-- policies, grants), recreates the eight functions with 79's text and 79's owner/ACL, and re-widens the audit CHECKs to the 94 text
-- when they are exactly the 96 text. Rows are NOT restored. Rollback order: 96, 95, 94, 99, 93, 92, 91, 90.

begin;

-- 0 preflight --------------------------------------------------------------------------------------------
create function pg_temp.ats96_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;
create function pg_temp.ats96_check_text(p_col text, p_vals text[]) returns text language sql immutable as $$
  select 'CHECK ((' || p_col || ' = ANY (ARRAY[' || string_agg(quote_literal(v) || '::text', ', ' order by o) || '])))'
    from unnest(p_vals) with ordinality u(v, o)
$$;

do $pre$
declare
  v_et94 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_et96 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_ac94 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_ac96 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_cur_et text; v_cur_ac text; v_rows bigint := 0; v_dep text; v_sla_fns text[] := array[
    'ats.fn_pause_sla_clock(uuid,integer)','ats.fn_resume_sla_clock(uuid,integer)','ats.fn_complete_sla_clock(uuid,integer)',
    'ats.fn_sla_command_79(uuid,integer,text)','ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz)','ats.fn_read_sla_clocks(text,uuid[])',
    'ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz)','ats.fn_sla_interface_79(text)'];
begin
  if to_regclass('ats.audit_event') is null then
    raise exception 'ATS96_PRECONDITION: ats.audit_event is missing. Nothing was changed.' using errcode = '55000';
  end if;
  if to_regprocedure('ats.fn_set_interview_panel(uuid,integer,uuid[])') is null then
    raise exception 'ATS96_PRECONDITION: ats.fn_set_interview_panel (94) is missing; apply 94 first. Nothing was changed.' using errcode = '55000';
  end if;
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  if (v_cur_et is distinct from pg_temp.ats96_check_text('entity_type', v_et94) and v_cur_et is distinct from pg_temp.ats96_check_text('entity_type', v_et96))
     or (v_cur_ac is distinct from pg_temp.ats96_check_text('action', v_ac94) and v_cur_ac is distinct from pg_temp.ats96_check_text('action', v_ac96)) then
    raise exception 'ATS96_PRECONDITION: the audit CHECKs are neither the 94 nor the 96 definition (apply 94 first). Nothing was changed.' using errcode = '55000';
  end if;
  if to_regclass('ats.sla_clock') is not null then
    execute 'select count(*) from ats.sla_clock' into v_rows;
    if v_rows > 0 and coalesce(current_setting('ats.confirm_drop_sla_clock', true), '') <> 'yes' then
      raise exception 'ATS96_PRECONDITION: ats.sla_clock holds % row(s) and this file deletes them. To confirm: select set_config(''ats.confirm_drop_sla_clock'', ''yes'', false); then run it again. Nothing was changed.', v_rows
        using errcode = '55000';
    end if;
    -- nothing but the SLA functions may depend on the table (a view, a foreign key, another function's trigger ...).
    select string_agg(distinct d.classid::regclass::text || ' ' || d.objid, ', ') into v_dep
      from pg_depend d
     where d.refobjid = 'ats.sla_clock'::regclass and d.deptype in ('n', 'a')
       and d.classid not in ('pg_rewrite'::regclass, 'pg_constraint'::regclass, 'pg_attrdef'::regclass, 'pg_policy'::regclass, 'pg_class'::regclass, 'pg_trigger'::regclass)
       and not (d.classid = 'pg_proc'::regclass and d.objid::regprocedure::text = any (select replace(x, 'timestamptz', 'timestamp with time zone') from unnest(v_sla_fns) x));
    if v_dep is not null then
      raise exception 'ATS96_PRECONDITION: something other than the SLA functions depends on ats.sla_clock: %. Nothing was changed.', v_dep using errcode = '55000';
    end if;
    if exists (select 1 from pg_constraint c where c.confrelid = 'ats.sla_clock'::regclass) then
      raise exception 'ATS96_PRECONDITION: a foreign key references ats.sla_clock. Nothing was changed.' using errcode = '55000';
    end if;
  end if;
end $pre$;

-- 1 drop the SLA functions (callers first, then what they call) ---------------------------------------------
drop function if exists ats.fn_pause_sla_clock(uuid,integer);
drop function if exists ats.fn_resume_sla_clock(uuid,integer);
drop function if exists ats.fn_complete_sla_clock(uuid,integer);
drop function if exists ats.fn_sla_command_79(uuid,integer,text);
drop function if exists ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz);
drop function if exists ats.fn_read_sla_clocks(text,uuid[]);
drop function if exists ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz);
drop function if exists ats.fn_sla_interface_79(text);

-- 2 drop the table ------------------------------------------------------------------------------------------
drop table if exists ats.sla_clock;

-- 3 audit CHECKs: narrowed only when no audit row uses an SLA value --------------------------------------------
do $chk$
declare
  v_et94 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','SLA_CLOCK','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_et96 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA',
                         'INTERVIEW_ASSESSMENT','INTERVIEW_RESPONSE','INTERVIEW_SCREENING_EVIDENCE','RATING_IMPROVEMENT_REQUEST','VENDOR_METRIC_POINT',
                         'RTR_AUTHORIZATION','SUBMISSION'];
  v_ac94 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED',
                         'SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_ac96 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED',
                         'ASSESSMENT_CREATED','ASSESSMENT_STATUS_CHANGED','RESPONSE_RECORDED','SCREENING_EVIDENCE_RECORDED',
                         'RATING_REQUEST_CREATED','RATING_REQUEST_ADVANCED','VENDOR_METRIC_RECORDED',
                         'INTERVIEW_CANCELLED','INTERVIEW_RESCHEDULED','RTR_REVOKED','QUOTA_RELEASED','SUBMISSION_WITHDRAWN','INTERVIEW_PANEL_SET'];
  v_cur_et text; v_cur_ac text; v_n bigint;
begin
  select pg_get_constraintdef(oid) into v_cur_et from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_entity_type_check';
  select pg_get_constraintdef(oid) into v_cur_ac from pg_constraint where conrelid = 'ats.audit_event'::regclass and conname = 'audit_event_action_check';
  select count(*) into v_n from ats.audit_event
   where entity_type = 'SLA_CLOCK' or action in ('SLA_CLOCK_STARTED','SLA_CLOCK_PAUSED','SLA_CLOCK_RESUMED','SLA_CLOCK_COMPLETED');
  if v_n > 0 then
    raise notice '96: % audit_event row(s) use an SLA value; the audit CHECKs stay widened on purpose (audit rows are never deleted).', v_n;
  else
    if v_cur_et = pg_temp.ats96_check_text('entity_type', v_et94) then
      alter table ats.audit_event drop constraint audit_event_entity_type_check;
      execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))', pg_temp.ats96_array_sql(v_et96));
    end if;
    if v_cur_ac = pg_temp.ats96_check_text('action', v_ac94) then
      alter table ats.audit_event drop constraint audit_event_action_check;
      execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))', pg_temp.ats96_array_sql(v_ac96));
    end if;
  end if;
end $chk$;

commit;

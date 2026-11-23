-- 79_ats_write_paths_PROPOSED_rollback.sql
-- Inverse of 79. ALWAYS drops 79's functions and helpers. The two ats.audit_event CHECKs:
--   * no audit row uses a 79 entity_type/action -> restored to the exact 74 text;
--   * otherwise they are KEPT widened on purpose (a narrower CHECK cannot be added while rows use the new values) and a
--     NOTICE names the row count. Audit rows are never deleted. Re-applying 79 afterwards is idempotent (its preflight
--     accepts the widened text as a no-op).
-- Rows written by 79's functions in the ats tables are left in place. Idempotent: a re-run is a no-op.
-- Run it before the 78 rollback: 79's ats.fn_can_see_rates_79() depends on 78's fn_can_see_rates (pg_depend), so the
-- 78 rollback fails with 2BP01 while 79 is installed.
begin;

create function pg_temp.ats79_array_sql(p_vals text[]) returns text language sql immutable as $$
  select 'ARRAY[' || string_agg(quote_literal(v), ', ' order by o) || ']' from unnest(p_vals) with ordinality u(v, o)
$$;

do $rb$
declare
  v_et74 text[] := array['OFFER','INTERVIEW','INTERVIEW_SCORECARD','VENDOR_QUOTA'];
  v_ac74 text[] := array['OFFER_CREATED','OFFER_SUBMITTED_FOR_APPROVAL','OFFER_DECIDED','INTERVIEW_COMPLETED','SCORECARD_SUBMITTED','QUOTA_CONSUMED'];
  v_n bigint;
begin
  if to_regclass('ats.audit_event') is null then
    raise exception '79 rollback: ats.audit_event missing. Nothing was changed.' using errcode = '55000';
  end if;
  select count(*) into v_n from ats.audit_event where entity_type <> all (v_et74) or action <> all (v_ac74);
  if v_n > 0 then
    raise notice '79 rollback: % audit_event row(s) use a 79 entity_type/action; the audit CHECKs stay widened on purpose (rows are never deleted). Re-applying 79 is idempotent.', v_n;
    return;
  end if;
  alter table ats.audit_event drop constraint if exists audit_event_entity_type_check;
  alter table ats.audit_event drop constraint if exists audit_event_action_check;
  execute format('alter table ats.audit_event add constraint audit_event_entity_type_check check (entity_type = any (%s))',
                 pg_temp.ats79_array_sql(v_et74));
  execute format('alter table ats.audit_event add constraint audit_event_action_check check (action = any (%s))',
                 pg_temp.ats79_array_sql(v_ac74));
end $rb$;

drop function if exists ats.fn_create_assessment(uuid,text,text,text,integer);
drop function if exists ats.fn_set_assessment_status(uuid,integer,text);
drop function if exists ats.fn_record_response(uuid,uuid,uuid,text,numeric,jsonb);
drop function if exists ats.fn_record_screening_evidence(uuid,text,text,text);
drop function if exists ats.fn_request_rating_improvement(uuid,numeric);
drop function if exists ats.fn_advance_rating_request(uuid,integer,text,text);
drop function if exists ats.fn_start_sla_clock(text,uuid,timestamptz,timestamptz);
drop function if exists ats.fn_pause_sla_clock(uuid,integer);
drop function if exists ats.fn_resume_sla_clock(uuid,integer);
drop function if exists ats.fn_complete_sla_clock(uuid,integer);
drop function if exists ats.fn_read_sla_clocks(text,uuid[]);
drop function if exists ats.fn_record_vendor_metric(uuid,text,date,date,numeric,text);
drop function if exists ats.fn_sla_command_79(uuid,integer,text);
drop function if exists ats.fn_sla_interface_79(text);
drop function if exists ats.fn_sla_state(timestamptz,timestamptz,timestamptz,timestamptz,timestamptz);
drop function if exists ats.fn_lock_interview_79(bigint,uuid);
drop function if exists ats.fn_can_see_rates_79();
drop function if exists ats.fn_guard_79(text[],text);

commit;

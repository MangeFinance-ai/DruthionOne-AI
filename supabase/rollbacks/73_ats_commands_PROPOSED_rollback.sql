-- Rollback for 73_ats_commands_PROPOSED.sql. Functions hold no data; re-runnable.
drop function if exists ats.fn_create_application(uuid,uuid);
drop function if exists ats.fn_transition_stage(uuid,integer,text,text);
drop function if exists ats.fn_sign_rtr(uuid,text,text,text,text,text,text,date);
drop function if exists ats.fn_prepare_submission(uuid,integer,uuid,uuid,numeric,numeric);
drop function if exists ats.fn_send_submission(uuid,integer,uuid);
drop function if exists ats.fn_reserve_vendor_quota(uuid,uuid,integer);
drop function if exists ats.fn_log_submission_event(uuid,integer,text,text,text);
drop function if exists ats.fn_schedule_interview(uuid,text,text,timestamptz,timestamptz,text,text,jsonb);
drop function if exists ats.fn_submit_scorecard(uuid,text,text,numeric,numeric,numeric,numeric);
drop function if exists ats.fn_decide_offer(uuid,integer,text);

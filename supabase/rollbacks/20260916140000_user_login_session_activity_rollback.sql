-- Rollback for 20260916140000_user_login_session_activity.sql
--
-- Drops the write functions, the table (and therefore its policies/indexes/constraints with it).
-- Data note: this DELETES all recorded session-activity history. There is no separate archive --
-- if audit history must be preserved, export user_login_session before running this.

begin;

drop function if exists admin.fn_record_activity_ping(text, bigint, bigint);
drop function if exists admin.fn_record_logout_event(text);
drop function if exists admin.fn_record_login_event(text, bigint, bigint);
drop table if exists app_audit.user_login_session;

commit;

notify pgrst, 'reload schema';

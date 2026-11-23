-- Rollback for mfin_p2_02_audit_event_PROPOSED.sql
begin;

drop function if exists mfin.fn_mfin_log_audit_event(text, text, uuid, jsonb);
drop table if exists mfin.audit_event;

notify pgrst, 'reload schema';

commit;

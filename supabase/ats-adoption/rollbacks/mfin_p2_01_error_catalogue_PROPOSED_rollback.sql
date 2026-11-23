-- Rollback for mfin_p2_01_error_catalogue_PROPOSED.sql
begin;

drop function if exists mfin.fn_mfin_raise(text, jsonb);
drop table if exists mfin.operation_log;
drop table if exists mfin.business_error;

notify pgrst, 'reload schema';

commit;

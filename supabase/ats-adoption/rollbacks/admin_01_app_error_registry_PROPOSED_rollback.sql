-- Rollback for admin_01_app_error_registry_PROPOSED.sql
--
-- Removes the platform error registry, its log, the raise helper, the
-- client-facing logging function and the prefix guard. The log is dropped
-- with its rows: it only ever holds diagnostic records written by
-- fn_record_app_error_log, and if this registry is being rolled back those
-- records reference codes that will no longer exist. The NOTICE below
-- reports how many log rows are being discarded so the decision is visible,
-- not silent.
--
-- The live mfin.business_error / mfin.operation_log (from mfin_p2_01) were
-- not touched by the forward file and are not touched here.

begin;

do $$
declare v_count int;
begin
  if exists (select 1 from information_schema.tables where table_schema = 'admin' and table_name = 'app_error_log') then
    select count(*) into v_count from admin.app_error_log;
    if v_count > 0 then
      raise notice 'Discarding % admin.app_error_log row(s) with this rollback.', v_count;
    end if;
  end if;
end $$;

drop function if exists admin.fn_app_raise(text, jsonb);
drop function if exists admin.fn_record_app_error_log(uuid, text, jsonb);
drop table if exists admin.app_error_log;
drop trigger if exists trg_admin_guard_app_error_code_prefix on admin.app_error_code;
drop function if exists admin.fn_admin_guard_app_error_code_prefix();
drop table if exists admin.app_error_code;

notify pgrst, 'reload schema';

commit;

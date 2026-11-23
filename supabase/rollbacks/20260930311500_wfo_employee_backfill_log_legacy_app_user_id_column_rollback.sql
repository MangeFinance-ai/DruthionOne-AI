-- Rollback for 20260930311500_wfo_employee_backfill_log_legacy_app_user_id_column.sql
--
-- Drops the legacy_app_user_id column and its partial unique index, and restores auth_user_id to
-- NOT NULL. Safe only if no row actually uses legacy_app_user_id (this migration never wrote one --
-- it only ever added the column, empty, for 312000's query to compile against).

begin;

do $preflight$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_backfill_log' and column_name = 'legacy_app_user_id') then
    raise exception 'legacy_app_user_id column not found. Nothing was changed.';
  end if;
  if exists (select 1 from wfo.wfo_employee_backfill_log where legacy_app_user_id is not null) then
    raise exception 'Rollback refused: legacy_app_user_id has real data (written by something other than this migration, which never wrote any). Resolve manually.';
  end if;
  if exists (select 1 from wfo.wfo_employee_backfill_log where auth_user_id is null) then
    raise exception 'Rollback refused: a row has a null auth_user_id -- restoring NOT NULL would fail on it, and that row was not created by this migration either.';
  end if;
end $preflight$;

drop index if exists wfo.wfo_employee_backfill_log_org_legacy_key;
alter table wfo.wfo_employee_backfill_log drop column if exists legacy_app_user_id;
alter table wfo.wfo_employee_backfill_log alter column auth_user_id set not null;

do $postcheck$
begin
  if exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_backfill_log' and column_name = 'legacy_app_user_id') then
    raise exception 'Postcondition failed: legacy_app_user_id still exists after rollback.';
  end if;
  raise notice 'Rollback postcondition passed.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';

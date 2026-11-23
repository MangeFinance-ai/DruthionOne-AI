-- admin.fn_administration_employee_directory() (20260930312000) reads
-- wfo.wfo_employee_backfill_log.legacy_app_user_id to resolve the transitional login-management
-- bridge for an employee. That column is only ever added by 20260930311000's own schema change --
-- confirmed live, reproducing the actual runtime failure before writing this fix:
--
--   42703: column l.legacy_app_user_id does not exist
--
-- 20260930311000 bundles that schema change together with wfo.fn_backfill_existing_app_users and a
-- real, data-writing invocation of it (one wfo.wfo_employee row per existing organization
-- membership platform-wide) in the SAME transaction -- deliberately not run here. Per explicit
-- instruction: the test identities at Druthion Operations that migration would otherwise backfill
-- are being removed with that organization instead (via the existing root cascade-delete flow),
-- not turned into employee records first. admin@druthion.com already has a valid employee record
-- from 20260930310000 and needs nothing backfilled -- only this column needs to exist for the
-- directory's query to run at all.
--
-- This is the exact schema-only prefix of 20260930311000's own Part, extracted verbatim (same
-- IF NOT EXISTS guards) so applying the real 20260930311000 later, if ever decided, is still a
-- clean no-op on these two statements.
--
-- Reversible: supabase/rollbacks/20260930311500_wfo_employee_backfill_log_legacy_app_user_id_column_rollback.sql

begin;

do $preflight$
begin
  if to_regclass('wfo.wfo_employee_backfill_log') is null then
    raise exception '20260930311500 requires wfo.wfo_employee_backfill_log (20260930310000). Nothing was changed.';
  end if;
end $preflight$;

alter table wfo.wfo_employee_backfill_log alter column auth_user_id drop not null;
alter table wfo.wfo_employee_backfill_log add column if not exists legacy_app_user_id bigint;
create unique index if not exists wfo_employee_backfill_log_org_legacy_key
  on wfo.wfo_employee_backfill_log (organization_id, legacy_app_user_id)
  where legacy_app_user_id is not null;

do $postcheck$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'wfo' and table_name = 'wfo_employee_backfill_log' and column_name = 'legacy_app_user_id') then
    raise exception 'Postcondition failed: legacy_app_user_id column was not added. Rolling back.';
  end if;
  if not exists (select 1 from pg_indexes where schemaname = 'wfo' and tablename = 'wfo_employee_backfill_log' and indexname = 'wfo_employee_backfill_log_org_legacy_key') then
    raise exception 'Postcondition failed: the partial unique index was not created. Rolling back.';
  end if;
  raise notice '20260930311500 postconditions passed. admin.fn_administration_employee_directory() can now resolve wfo_employee_backfill_log.legacy_app_user_id. No employee records were created -- that remains 20260930311000''s own, separate, not-yet-applied decision.';
end $postcheck$;

commit;

notify pgrst, 'reload schema';

-- "Rollback" for migrations/20261007250000_drop_app_user.sql.
-- ⚠️ A dropped table cannot be un-dropped by SQL. The ONLY recovery is the logical backup that the final-drop preflight required you to take:
--     pg_restore / psql the backup of admin.app_user_quarantine_20261007, then run rollbacks/20261007230000_app_user_quarantine_rollback.sql (rename back) and the earlier stage rollbacks.
-- This script therefore does nothing but tell you so, and refuses to run if the table is already present.
do $$ begin
  if to_regclass('admin.app_user_quarantine_20261007') is not null then
    raise notice 'The quarantine table is present; the final drop was not applied. Nothing to do.';
  else
    raise exception 'The quarantine table was dropped. Restore it from the pre-drop logical backup (see docs/APP-USER-DECOMMISSION-PLAN.md, Recovery), then run the quarantine rollback.';
  end if;
end $$;

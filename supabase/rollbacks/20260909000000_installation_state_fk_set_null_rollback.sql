-- Rollback for supabase/migrations/20260909000000_installation_state_fk_set_null.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.
-- Restores the original NO ACTION behavior (not recommended -- this is what caused the bug).

begin;

alter table app_audit.installation_state drop constraint installation_state_completed_by_user_id_fkey;
alter table app_audit.installation_state
  add constraint installation_state_completed_by_user_id_fkey
  foreign key (completed_by_user_id) references admin.app_user (user_id);

commit;

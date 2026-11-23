-- Rollback for supabase/migrations/20260909030000_restore_app_user_select_policy.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.
--
-- Not recommended: this drops the policy that lets any authenticated user read their own
-- profile, reproducing the exact "empty result for everyone, including yourself" bug this
-- migration fixed.

begin;
drop policy if exists app_user_select on admin.app_user;
commit;

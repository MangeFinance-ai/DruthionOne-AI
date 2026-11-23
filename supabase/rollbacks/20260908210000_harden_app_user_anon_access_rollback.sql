-- Rollback for supabase/migrations/20260908210000_harden_app_user_anon_access.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.
--
-- Restores the original blanket grant. There should be no reason to run this -- it reopens
-- surface area RLS was the only thing protecting.
grant insert, select, update, delete, truncate, references, trigger on admin.app_user to anon;

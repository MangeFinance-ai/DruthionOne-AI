-- Rollback for supabase/migrations/20260908220000_bootstrap_administrator.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.

drop function if exists admin.fn_bootstrap_register_administrator(text, text, bigint, bigint, bigint, text, text, text);
drop function if exists admin.fn_platform_initialized();

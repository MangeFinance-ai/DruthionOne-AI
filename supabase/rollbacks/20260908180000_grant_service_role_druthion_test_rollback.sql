-- Rollback for supabase/migrations/20260908180000_grant_service_role_druthion_test.sql
--
-- This is a plain SQL script, not a migration -- Supabase does not auto-run it.
-- Run manually (SQL editor or `psql -f`) only if you need to undo the migration.

begin;

alter default privileges in schema admin revoke all on routines from service_role;
alter default privileges in schema admin revoke all on sequences from service_role;
alter default privileges in schema admin revoke all on tables from service_role;

revoke all on all routines in schema admin from service_role;
revoke all on all sequences in schema admin from service_role;
revoke all on all tables in schema admin from service_role;
revoke usage on schema admin from service_role;

commit;

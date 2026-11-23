-- The admin schema was originally exposed with USAGE and default privileges granted
-- only to anon/authenticated (set up outside these tracked migrations, before this repo's
-- migration history starts). service_role was never included, so any Edge Function using the
-- service-role key to touch this schema fails with "permission denied for schema admin"
-- (Postgres schema/table grants are separate from Row Level Security -- service_role bypasses
-- RLS but still needs its own USAGE/SELECT/etc. grants like any other role). This went unnoticed
-- because set-temporary-password was the first Edge Function to actually query this schema.
grant usage on schema admin to service_role;
grant all on all tables in schema admin to service_role;
grant all on all sequences in schema admin to service_role;
grant all on all routines in schema admin to service_role;

alter default privileges in schema admin grant all on tables to service_role;
alter default privileges in schema admin grant all on sequences to service_role;
alter default privileges in schema admin grant all on routines to service_role;

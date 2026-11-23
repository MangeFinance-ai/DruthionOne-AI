-- Root-cause fix for post-bootstrap sign-in returning an empty app_user lookup for every user,
-- including reading one's own row.
--
-- Diagnosis (verified against the live database, not assumed):
--   - RLS is enabled on admin.app_user (confirmed: relrowsecurity = true).
--   - Only app_user_insert/update/delete policies existed -- app_user_select was gone entirely.
--   - With RLS on and zero applicable policy for a command, Postgres denies it by default for
--     every role -- PostgREST still returns 200 with an empty array (not an error), which is
--     exactly what the browser showed for Havi Sharma's own auth_user_id lookup.
--   - Confirmed by simulating her exact JWT context (role authenticated, request.jwt.claims with
--     her real sub) directly in Postgres: auth.uid() resolved correctly to her UUID, but the
--     same SELECT that finds her row under a privileged connection returned zero rows under that
--     simulated session -- proving the RLS gap, not a data, session, or schema-cache problem.
--   - This policy was never dropped by any migration in this repository; it must have been
--     removed by a direct change outside these tracked migrations.
--
-- Restores the same two-clause policy this table has used throughout this project: read your
-- own row, or read what fn_can_view_app_user's existing organization/interface-privilege rules
-- allow. (The historical third clause for organization_id IS NULL belonged to the abandoned
-- public-signup feature and is not restored -- organization_id is mandatory again.)

begin;

drop policy if exists app_user_select on admin.app_user;
create policy app_user_select on admin.app_user for select to authenticated
using (
  auth_user_id = auth.uid()
  or admin.fn_can_view_app_user(user_id, organization_id, array['APP_USERS', 'USER_ROLES', 'ACCESS_ASSIGNMENTS', 'ACCESS_USER_ASSIGNMENTS'])
);

commit;

-- Not required for a pure RLS policy change (PostgREST's schema cache concerns table/column/
-- function shapes, not policies, which are enforced fresh per query) -- included anyway since it
-- was asked for explicitly and costs nothing.
notify pgrst, 'reload schema';

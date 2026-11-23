-- Rollback for 20260926160000_restore_user_creation_request_functions.sql
--
-- ⚠️ Drops all 4 functions and the SELECT policy this migration added. The "Create App User"
--    request form (Organization Admins) and its approve/reject/provision flow (Platform Root)
--    start failing again with "Could not find the function ... in the schema cache" -- restores
--    the exact gap this migration closed, not a prior working state (none existed live before it).

begin;

set local check_function_bodies = off;

drop function if exists admin.fn_provision_app_user_from_request(bigint);
drop function if exists admin.fn_reject_user_creation_request(bigint, text);
drop function if exists admin.fn_approve_user_creation_request(bigint);
drop function if exists admin.fn_submit_user_creation_request(bigint, bigint, bigint, text, text, text, text, text, text, text, bigint, date);

drop policy if exists user_creation_request_select on admin.user_creation_request;
revoke select on admin.user_creation_request from authenticated;

do $$
begin
  raise warning 'user_creation_request workflow functions dropped -- submit/approve/reject/provision will fail again.';
end $$;

commit;

notify pgrst, 'reload schema';

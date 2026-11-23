begin;

create or replace function admin.fn_current_user_role_codes()
returns table (application_id bigint, role_code text)
language sql
stable
security definer
set search_path = admin, pg_temp
as $$
  select distinct r.application_id, r.role_code
  from admin.app_user u
  join admin.user_role ur on ur.user_id = u.user_id and ur.status = true
  join admin.role r on r.role_id = ur.role_id and r.status = true
  where u.auth_user_id = auth.uid() and u.status = true;
$$;

revoke all on function admin.fn_current_user_role_codes() from public, anon;
grant execute on function admin.fn_current_user_role_codes() to authenticated;

commit;

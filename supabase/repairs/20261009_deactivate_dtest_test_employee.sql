-- Deactivates the TEST employee dtest@dts.com (Test Disney, Disney Entertainment) created on 2026-10-09 through the deployed provision-employee function to prove employee creation end to end.
-- Nothing is deleted: employment status -> terminated, membership and role rows -> inactive. (The Auth account is banned separately through the Auth Admin API.)
begin;
do $pre$ declare v_n int; begin
  select count(*) into v_n from wfo.wfo_employee e where lower(e.work_email) = 'dtest@dts.com' and e.organization_id = 121 and e.auth_user_id is not null and e.created_at > now() - interval '2 days';
  if v_n <> 1 then raise exception 'PRECONDITION: expected exactly one recent dtest@dts.com employee in organization 121, found %. Nothing was changed.', v_n; end if;
end $pre$;
update admin.user_role ur set status = false, deactivated_at = now(), updated_at = now() from wfo.wfo_employee e where lower(e.work_email) = 'dtest@dts.com' and e.organization_id = 121 and ur.auth_user_id = e.auth_user_id and ur.status;
update admin.user_organization uo set status = false, updated_at = now() from wfo.wfo_employee e where lower(e.work_email) = 'dtest@dts.com' and e.organization_id = 121 and uo.auth_user_id = e.auth_user_id and uo.status;
update wfo.wfo_employee set employment_status = 'terminated' where lower(work_email) = 'dtest@dts.com' and organization_id = 121 and employment_status <> 'terminated';
do $post$ begin
  if exists (select 1 from admin.user_role ur join wfo.wfo_employee e on e.auth_user_id = ur.auth_user_id where lower(e.work_email) = 'dtest@dts.com' and ur.status) then raise exception 'POSTCHECK: active role rows remain. Rolling back.'; end if;
  if exists (select 1 from admin.user_organization uo join wfo.wfo_employee e on e.auth_user_id = uo.auth_user_id where lower(e.work_email) = 'dtest@dts.com' and uo.status) then raise exception 'POSTCHECK: active membership remains. Rolling back.'; end if;
end $post$;
commit;

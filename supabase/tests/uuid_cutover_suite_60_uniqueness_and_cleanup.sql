-- Druthion One -- UUID cutover suite, part 60: one effective assignment per grant key, idempotent provisioning, the administrator preserved, and (when stage 1b ran) the approved temporary identities gone.
-- LOCAL scratch database; writes inside a transaction that ROLLS BACK.
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_uid(p_uid uuid) returns void language plpgsql as $$ begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;

do $$
declare
  v_admin uuid; v_oa uuid; v_org bigint; v_target uuid; v_emp_role bigint; v_n bigint; v_m bigint; v_msg text; v_row admin.user_role%rowtype; v_res jsonb; v_removed bigint;
  v_verification jsonb; v_retained uuid; v_old_role bigint; v_new_role bigint;
begin
  perform pg_temp.chk('60.1 the one-active-assignment unique index exists and is partial on status',
    exists (select 1 from pg_indexes where schemaname = 'admin' and indexname = 'uq_user_role_active_assignment' and indexdef ilike '%unique%' and indexdef ilike '%where status%'));
  select count(*) into v_n from (select 1 from admin.user_role where status group by auth_user_id, organization_id, role_id, application_id, module_id, interface_id having count(*) > 1) g;
  perform pg_temp.chk('60.2 no duplicate active grant groups remain', v_n = 0, v_n::text);

  -- 60.3 a direct duplicate active insert is refused by the database itself
  select * into v_row from admin.user_role where status limit 1;
  begin
    insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
      values (v_row.auth_user_id, v_row.role_id, v_row.organization_id, v_row.application_id, v_row.module_id, v_row.interface_id, true);
    v_msg := null;
  exception when unique_violation then v_msg := 'unique_violation';
  end;
  perform pg_temp.chk('60.3 inserting the same active grant twice is refused (unique_violation)', v_msg = 'unique_violation', coalesce(v_msg, 'no error'));

  -- 60.4 ...but an INACTIVE copy is history, not a duplicate
  begin
    insert into admin.user_role (auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status)
      values (v_row.auth_user_id, v_row.role_id, v_row.organization_id, v_row.application_id, v_row.module_id, v_row.interface_id, false);
    v_msg := 'ok';
  exception when others then v_msg := sqlerrm;
  end;
  perform pg_temp.chk('60.4 an inactive copy of an active grant is allowed (history)', v_msg = 'ok', v_msg);

  -- 60.5 idempotent provisioning: the same employee role granted three times -> one effective assignment
  select ur.auth_user_id, ur.organization_id into v_oa, v_org from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
   where ur.status and exists (select 1 from wfo.wfo_employee e where e.organization_id = ur.organization_id and e.auth_user_id <> ur.auth_user_id) limit 1;
  select e.auth_user_id into v_target from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id <> v_oa limit 1;
  select role_id into v_emp_role from admin.role where role_code = 'EMPLOYEE' and organization_id is null;
  insert into admin.organization_role (organization_id, role_id, status) select v_org, v_emp_role, true where not exists (select 1 from admin.organization_role where organization_id = v_org and role_id = v_emp_role);
  update admin.organization_role set status = true where organization_id = v_org and role_id = v_emp_role;
  update admin.user_context set active_organization_id = v_org where auth_user_id = v_oa;
  delete from admin.user_role where auth_user_id = v_target and organization_id = v_org;
  perform pg_temp.as_uid(v_oa);
  perform admin.fn_assign_access(array[v_target], array[v_org], v_emp_role);
  select count(*) into v_n from admin.user_role where auth_user_id = v_target and organization_id = v_org and role_id = v_emp_role and status;
  v_res := admin.fn_assign_access(array[v_target], array[v_org], v_emp_role);
  perform admin.fn_assign_access(array[v_target, v_target], array[v_org, v_org], v_emp_role);
  reset role;
  select count(*) into v_m from admin.user_role where auth_user_id = v_target and organization_id = v_org and role_id = v_emp_role and status;
  perform pg_temp.chk('60.5 granting the same role three times leaves exactly one effective assignment', v_n > 0 and v_m = v_n and (v_res ->> 'rows_created')::int = 0, v_n || ' -> ' || v_m);
  perform wfo.fn_materialize_employee_role(v_target, v_org, v_emp_role);
  select count(*) into v_m from admin.user_role where auth_user_id = v_target and organization_id = v_org and role_id = v_emp_role and status;
  perform pg_temp.chk('60.6 wfo.fn_materialize_employee_role is idempotent too', v_m = v_n, v_n || ' -> ' || v_m);

  -- 60.7 the administrator
  select u.id into v_admin from auth.users u where lower(u.email::text) in ('admin@druthion.com', 'user1@scratch.test') and u.deleted_at is null limit 1;
  perform pg_temp.chk('60.7 the administrator Auth account exists, holds global ADMIN (role_id 1) and has exactly one canonical employee',
    v_admin is not null and exists (select 1 from admin.user_role where auth_user_id = v_admin and role_id = 1 and status) and (select count(*) from wfo.wfo_employee where auth_user_id = v_admin) = 1);
  perform pg_temp.as_uid(v_admin);
  v_res := admin.fn_current_identity_and_access(null);
  reset role;
  perform pg_temp.chk('60.8 the administrator resolves as System Administrator with an employee profile, independent of any organization', (v_res -> 'principal' ->> 'is_system_administrator')::boolean and (v_res -> 'principal' -> 'profile' ->> 'source') = 'EMPLOYEE');

  -- Stage 1b: the exact six identities are archived and absent, the retained
  -- assignment converged without changing its effective 41-grant set, and the
  -- obsolete role cannot be assigned again.
  select count(*) into v_removed from information_schema.tables where table_schema = 'app_audit' and table_name = 'cutover_deleted_row_archive';
  if v_removed > 0 and exists (select 1 from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'auth.users') then
    select row_data into v_verification from app_audit.cutover_deleted_row_archive
    where migration = '20261007102000' and table_name = 'verification.20261007102000';
    v_retained := (v_verification ->> 'retained_auth_user_id')::uuid;
    select role_id into v_old_role from admin.role where role_code = 'MFINADMIN';
    select role_id into v_new_role from admin.role where role_code = 'MFIN_ADMIN';

    perform pg_temp.chk('60.9 the approved temporary identities are gone from auth.users, user_role, user_organization and wfo_employee',
      not exists (select 1 from app_audit.cutover_deleted_row_archive a where a.migration = '20261007102000' and a.table_name = 'auth.users'
                   and (exists (select 1 from auth.users u where u.id = (a.row_data ->> 'id')::uuid)
                     or exists (select 1 from admin.user_role r where r.auth_user_id = (a.row_data ->> 'id')::uuid)
                     or exists (select 1 from admin.user_organization m where m.auth_user_id = (a.row_data ->> 'id')::uuid)
                     or exists (select 1 from wfo.wfo_employee e where e.auth_user_id = (a.row_data ->> 'id')::uuid))));
    perform pg_temp.chk('60.10 exactly six identities were archived, and none is the administrator',
      (select count(*) from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'auth.users') = 6
      and not exists (select 1 from app_audit.cutover_deleted_row_archive where migration = '20261007102000' and table_name = 'auth.users' and (row_data ->> 'id')::uuid = v_admin));
    perform pg_temp.chk('60.11 the archive contains exactly legacy app_user ids 9 through 14',
      (select array_agg((row_data ->> 'user_id')::bigint order by (row_data ->> 'user_id')::bigint)
       from app_audit.cutover_deleted_row_archive
       where migration = '20261007102000' and table_name = 'admin.app_user') = array[9,10,11,12,13,14]::bigint[]);
    perform pg_temp.chk('60.12 no retained employee was targeted and no WFO employee row was archived',
      not exists (
        select 1 from wfo.wfo_employee e
        join app_audit.cutover_deleted_row_archive a on a.migration = '20261007102000' and a.table_name = 'auth.users'
          and e.auth_user_id = (a.row_data ->> 'id')::uuid)
      and not exists (
        select 1 from app_audit.cutover_deleted_row_archive
        where migration = '20261007102000' and table_name like 'wfo.%'));
    perform pg_temp.chk('60.13 shared organization/application/role/interface/module/privilege definitions were not deleted',
      coalesce((v_verification ->> 'shared_definition_counts_unchanged')::boolean, false)
      and (select count(*) from admin.role where role_code in ('MFINADMIN', 'MFIN_ADMIN')) = 2);
    perform pg_temp.chk('60.14 MFINADMIN and MFIN_ADMIN were proven equivalent at 41 grants',
      (v_verification ->> 'source_and_target_grants')::int = 41
      and (v_verification ->> 'effective_grants_before')::int = 41
      and (v_verification ->> 'effective_grants_after')::int = 41
      and (v_verification ->> 'effective_grants_identical')::boolean);
    perform pg_temp.chk('60.15 the retained exact Auth UUID now has 41 MFIN_ADMIN rows and no MFINADMIN row',
      (select count(*) from admin.user_role where auth_user_id = v_retained and role_id = v_new_role and status) = 41
      and not exists (select 1 from admin.user_role where auth_user_id = v_retained and role_id = v_old_role and status));
    perform pg_temp.chk('60.16 MFINADMIN is retired but its historical definition and 41-grant matrix remain',
      not (select status from admin.role where role_id = v_old_role)
      and not exists (select 1 from admin.organization_role where role_id = v_old_role and status)
      and not exists (select 1 from admin.role_application where role_id = v_old_role and status)
      and (select count(*) from admin.role_interface_privilege where role_id = v_old_role and status) = 41);
    begin
      update admin.user_role set role_id = v_old_role
      where user_role_id = (select user_role_id from admin.user_role where auth_user_id = v_retained and role_id = v_new_role and status limit 1);
      v_msg := null;
    exception when others then v_msg := sqlerrm;
    end;
    perform pg_temp.chk('60.17 the database blocks any new active MFINADMIN assignment',
      v_msg like 'MFINADMIN is retired and cannot receive new active assignments%', coalesce(v_msg, 'no error'));
    perform pg_temp.chk('60.18 every removed temporary application row is archived with per-table totals',
      jsonb_typeof(v_verification -> 'temporary_dependent_rows') = 'object'
      and (select count(*) from app_audit.cutover_deleted_row_archive
           where migration = '20261007102000' and row_data ->> '__cutover_reason' = 'temporary_identity') >= 12);
  end if;
end $$;

select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'uniqueness/cleanup suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;

-- Druthion One -- UUID cutover suite, part 20: access management on Auth UUIDs (migration 20261007140000). LOCAL SCRATCH database; ends in ROLLBACK.
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_uid(p_uid uuid) returns void language plpgsql as $$ begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;
create function pg_temp.err(p_sql text, p_uid uuid) returns text language plpgsql as $$
declare m text; begin perform pg_temp.as_uid(p_uid);
  begin execute p_sql; exception when others then m := sqlerrm; end; reset role; return m; end $$;

do $$
declare
  v_oa uuid; v_org bigint; v_target uuid; v_emp_role bigint; v_nogrant_role bigint; v_res jsonb; v_n int; v_dups int; v_msg text; v_admin uuid;
begin
  -- an organization administrator, and a second member (with an employee record) of the same organization
  select ur.auth_user_id, ur.organization_id into v_oa, v_org from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
   where ur.status and exists (select 1 from wfo.wfo_employee e where e.organization_id = ur.organization_id and e.auth_user_id <> ur.auth_user_id) limit 1;
  select e.auth_user_id into v_target from wfo.wfo_employee e where e.organization_id = v_org and e.auth_user_id <> v_oa limit 1;
  select ur.auth_user_id into v_admin from admin.user_role ur where ur.role_id = 1 and ur.status limit 1;
  select role_id into v_emp_role from admin.role where role_code = 'EMPLOYEE' and organization_id is null;
  select role_id into v_nogrant_role from admin.role where role_code = 'MFINAD' and organization_id is null;
  delete from admin.user_role where auth_user_id = v_target and organization_id = v_org;
  insert into admin.organization_role (organization_id, role_id, status) select v_org, v_emp_role, true where not exists (select 1 from admin.organization_role where organization_id = v_org and role_id = v_emp_role);
  update admin.organization_role set status = true where organization_id = v_org and role_id = v_emp_role;
  insert into admin.organization_role (organization_id, role_id, status) select v_org, v_nogrant_role, true where not exists (select 1 from admin.organization_role where organization_id = v_org and role_id = v_nogrant_role);
  update admin.user_context set active_organization_id = v_org where auth_user_id = v_oa;

  -- 20.1 assign: one row per DISTINCT interface, no duplicates, written by auth_user_id only
  perform pg_temp.as_uid(v_oa);
  v_res := admin.fn_assign_access(array[v_target], array[v_org], v_emp_role);
  reset role;
  select count(*) into v_n from admin.user_role where auth_user_id = v_target and organization_id = v_org and role_id = v_emp_role and status;
  select count(*) into v_dups from (select 1 from admin.user_role where auth_user_id = v_target and role_id = v_emp_role and status group by interface_id having count(*) > 1) d;
  perform pg_temp.chk('20.1 assigning EMPLOYEE creates one row per distinct interface', v_n > 0 and v_n = (v_res ->> 'rows_created')::int and v_dups = 0, v_n || ' rows, ' || v_dups || ' dup groups');
  perform pg_temp.chk('20.2 the rows record the UUID assigner', (select bool_and(assigned_by_auth_user_id = v_oa) from admin.user_role where auth_user_id = v_target and role_id = v_emp_role));
  -- 20.3 idempotent
  perform pg_temp.as_uid(v_oa); v_res := admin.fn_assign_access(array[v_target], array[v_org], v_emp_role); reset role;
  perform pg_temp.chk('20.3 re-assigning is idempotent (0 rows created)', (v_res ->> 'rows_created')::int = 0);
  -- 20.4 zero-grant role refused
  v_msg := pg_temp.err(format('select admin.fn_assign_access(array[%L::uuid], array[%s], %s)', v_target, v_org, v_nogrant_role), v_oa);
  perform pg_temp.chk('20.4 a role with ZERO active grants cannot be assigned (refused, never reported as success)', v_msg like '%grants no interface%', coalesce(v_msg, '(no error)'));
  perform pg_temp.chk('20.5 ...and nothing was written for it', not exists (select 1 from admin.user_role where auth_user_id = v_target and role_id = v_nogrant_role));
  -- 20.6 unusable target
  update auth.users set banned_until = now() + interval '1 day' where id = v_target;
  v_msg := pg_temp.err(format('select admin.fn_assign_access(array[%L::uuid], array[%s], %s)', v_target, v_org, v_emp_role), v_oa);
  perform pg_temp.chk('20.6 an unusable (banned) Auth account cannot be assigned access', v_msg like '%invalid or inactive%', coalesce(v_msg, '(no error)'));
  update auth.users set banned_until = null where id = v_target;
  -- 20.7 ADMIN by a non-administrator
  v_msg := pg_temp.err(format('select admin.fn_assign_access(array[%L::uuid], array[%s], 1)', v_target, v_org), v_oa);
  perform pg_temp.chk('20.7 only a System Administrator may assign ADMIN', v_msg like '%Only a confirmed System Administrator%', coalesce(v_msg, '(no error)'));
  -- 20.8 an organization the caller cannot administer
  select o.organization_id into v_n from admin.organization o where o.status and o.organization_id not in (select organization_id from admin.user_organization where auth_user_id = v_oa and status) and o.organization_id <> admin.fn_provider_organization_id() limit 1;
  v_msg := pg_temp.err(format('select admin.fn_assign_access(array[%L::uuid], array[%s], %s)', v_target, v_n, v_emp_role), v_oa);
  perform pg_temp.chk('20.8 an organization the caller does not administer is refused', v_msg is not null, coalesce(v_msg, '(no error)'));
  -- 20.9 remove
  perform pg_temp.as_uid(v_oa); v_res := admin.fn_remove_access(v_target, v_org, v_emp_role); reset role;
  perform pg_temp.chk('20.9 removing access deactivates the rows and audits the UUID actor/target only', (v_res ->> 'rows_deactivated')::int > 0
    and exists (select 1 from admin.access_change_audit a where a.action = 'REMOVE' and a.actor_auth_user_id = v_oa and a.target_auth_user_id = v_target));
  -- 20.10 membership off deactivates roles
  perform pg_temp.as_uid(v_oa); perform admin.fn_assign_access(array[v_target], array[v_org], v_emp_role); perform admin.fn_set_user_organization_membership_status(v_target, v_org, false); reset role;
  perform pg_temp.chk('20.10 ending a membership deactivates that organization''s role rows', not exists (select 1 from admin.user_role where auth_user_id = v_target and organization_id = v_org and status));
  perform pg_temp.as_uid(v_oa); perform admin.fn_set_user_organization_membership_status(v_target, v_org, true); reset role;
  perform pg_temp.chk('20.11 a membership can be re-created by auth_user_id (the legacy user_id column no longer exists)', exists (select 1 from admin.user_organization where auth_user_id = v_target and organization_id = v_org and status));
  -- 20.12 grant core: no app_user
  perform pg_temp.chk('20.12 no rewritten function references the legacy identity', not exists (select 1 from pg_proc p where p.oid in ('admin.fn_assign_access(uuid[],bigint[],bigint)'::regprocedure,'admin.fn_remove_access(uuid,bigint,bigint)'::regprocedure,'admin.fn_sync_role_holders(bigint)'::regprocedure,'admin.fn_grant_application_admin_access_core(bigint,bigint)'::regprocedure) and p.prosrc ~ 'app_user|fn_legacy_user_id_for|fn_caller_user_id'));
end $$;
select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'access-management suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;

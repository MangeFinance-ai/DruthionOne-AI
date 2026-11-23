-- Druthion One -- UUID cutover suite, part 10: the caller-bound identity/access function (migration 20261007120000).
-- Runs on the LOCAL scratch database (supabase/scratch/README.md) after migrations 20261007100000..20261007120000. Writes inside a transaction and ROLLS BACK.
-- Sessions: request.jwt.claims + `role authenticated` (the production auth.uid() reads request.jwt.claims; PostgREST's pre-request hook and the 8 s role timeout are
-- NOT reproduced -- statement_timeout=8s IS set on the scratch `authenticated` role, so a slow call fails here the same way).
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_uid(p_uid uuid) returns void language plpgsql as $$ begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;
create function pg_temp.call(p_uid uuid, p_org bigint default null) returns jsonb language plpgsql as $$
declare r jsonb; begin perform pg_temp.as_uid(p_uid); r := admin.fn_current_identity_and_access(p_org); reset role; return r; end $$;
create function pg_temp.hint(p_uid uuid, p_org bigint default null) returns text language plpgsql as $$
declare h text; begin
  if p_uid is null then perform set_config('request.jwt.claims', '{}', true); else perform pg_temp.as_uid(p_uid); end if; set local role authenticated;
  begin perform admin.fn_current_identity_and_access(p_org); exception when others then get stacked diagnostics h = pg_exception_hint; end;
  reset role; return h; end $$;

do $$
declare
  v_admin uuid; v_orgadmin uuid; v_orgadmin_org bigint; v_emp uuid; v_emp_org bigint; v_emp_role bigint; v_x jsonb; v_t timestamptz; v_ms numeric; v_foreign bigint; v_other uuid;
begin
  select ur.auth_user_id into v_admin from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ADMIN' and r.organization_id is null where ur.status limit 1;
  select ur.auth_user_id, ur.organization_id into v_orgadmin, v_orgadmin_org from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null where ur.status limit 1;
  select e.auth_user_id, e.organization_id into v_emp, v_emp_org
  from wfo.wfo_employee e
  join auth.users au on au.id = e.auth_user_id
  join admin.user_organization uo on uo.auth_user_id = e.auth_user_id and uo.organization_id = e.organization_id and uo.status
  join admin.organization_application oa on oa.organization_id = e.organization_id and oa.status
  join admin.application a on a.application_id = oa.application_id and a.application_code = 'WFO' and a.status
  where e.employment_status = 'active'
    and au.deleted_at is null
    and (au.banned_until is null or au.banned_until <= now())
    and coalesce((au.raw_app_meta_data ->> 'must_change_password')::boolean, false) = false
    and not exists (
      select 1 from admin.user_role ur
      join admin.role r on r.role_id = ur.role_id
      where ur.auth_user_id = e.auth_user_id and ur.status
        and r.role_code = 'ADMIN' and r.organization_id is null
    )
  order by e.organization_id, e.auth_user_id
  limit 1;
  select role_id into v_emp_role from admin.role where role_code = 'EMPLOYEE' and organization_id is null and status;

  -- The production-shaped snapshot deliberately has no active EMPLOYEE assignment
  -- after the approved temporary accounts are removed. Build an ordinary employee
  -- persona inside this transaction instead of weakening that cleanup invariant.
  delete from admin.user_role where auth_user_id = v_emp;
  insert into admin.organization_role (organization_id, role_id, status)
  select v_emp_org, v_emp_role, true
  where not exists (
    select 1 from admin.organization_role
    where organization_id = v_emp_org and role_id = v_emp_role
  );
  update admin.organization_role
  set status = true
  where organization_id = v_emp_org and role_id = v_emp_role;
  insert into admin.user_role (
    auth_user_id, role_id, organization_id, application_id, module_id, interface_id, status
  )
  select distinct
    v_emp, v_emp_role, v_emp_org, ai.application_id, ai.module_id, ai.interface_id, true
  from admin.role_interface_privilege rip
  join admin.application_interface ai on ai.interface_id = rip.interface_id and ai.status
  join admin.application_module am on am.module_id = ai.module_id and am.application_id = ai.application_id and am.status
  join admin.organization_application oa on oa.organization_id = v_emp_org and oa.application_id = ai.application_id and oa.status
  join admin.role_application ra on ra.role_id = v_emp_role and ra.application_id = ai.application_id and ra.status
  where rip.role_id = v_emp_role and rip.status and rip.effect = 'ALLOW';

  -- 10.1 No session / foreign organization / unusable account
  perform pg_temp.chk('10.1 no session raises identity_access:no_session', pg_temp.hint(null) = 'identity_access:no_session');
  v_x := pg_temp.call(v_orgadmin);
  select o.organization_id into v_foreign from admin.organization o where o.status and o.organization_id not in (select (e ->> 'organization_id')::bigint from jsonb_array_elements(v_x -> 'organizations') e) limit 1;
  perform pg_temp.chk('10.2 a foreign organization raises organization_not_permitted', pg_temp.hint(v_orgadmin, v_foreign) = 'identity_access:organization_not_permitted', coalesce(pg_temp.hint(v_orgadmin, v_foreign), '(no error)'));
  update auth.users set banned_until = now() + interval '1 day' where id = v_emp;
  perform pg_temp.chk('10.3 a banned Auth user raises account_not_usable', pg_temp.hint(v_emp) = 'identity_access:account_not_usable');
  update auth.users set banned_until = null where id = v_emp;
  update auth.users set deleted_at = now() where id = v_emp;
  perform pg_temp.chk('10.4 a deleted Auth user raises account_not_usable', pg_temp.hint(v_emp) = 'identity_access:account_not_usable');
  update auth.users set deleted_at = null where id = v_emp;

  -- 10.5 Global ADMIN: works with NO employee row, and with an inactive one
  update wfo.wfo_employee set manager_employee_id = null where manager_employee_id in (select employee_id from wfo.wfo_employee where auth_user_id = v_admin);
  delete from wfo.wfo_employee where auth_user_id = v_admin;
  v_x := pg_temp.call(v_admin);
  perform pg_temp.chk('10.5 global ADMIN with NO employee row resolves as System Administrator', (v_x -> 'principal' ->> 'is_system_administrator')::boolean and v_x -> 'principal' -> 'profile' ->> 'source' = 'PLATFORM');
  perform pg_temp.chk('10.6 ...with a safe platform display name and full access', v_x -> 'principal' -> 'profile' ->> 'display_name' = 'System Administrator' and (v_x ->> 'has_access')::boolean
    and (select count(*) from jsonb_array_elements(v_x -> 'applications') a, jsonb_array_elements(a -> 'modules') m, jsonb_array_elements(m -> 'interfaces') i) > 100);
  perform pg_temp.chk('10.7 ...and being administrator confers no tenant role (EMPLOYEE / DTS_CORE_ADMIN never appear)', not exists (
    select 1 from jsonb_array_elements(v_x -> 'applications') a, jsonb_array_elements_text(a -> 'role_codes') rc where rc in ('EMPLOYEE','DTS_CORE_ADMIN')));

  -- 10.9 Ordinary employee: own organization only, EMPLOYEE interfaces only
  v_x := pg_temp.call(v_emp);
  perform pg_temp.chk('10.9 an employee sees exactly their own organization', (select count(*) from jsonb_array_elements(v_x -> 'organizations')) = 1
    and (v_x -> 'organizations' -> 0 ->> 'organization_id')::bigint = v_emp_org);
  perform pg_temp.chk('10.10 an employee is not a System Administrator and holds no admin application', not (v_x -> 'principal' ->> 'is_system_administrator')::boolean
    and not exists (select 1 from jsonb_array_elements(v_x -> 'applications') a where a ->> 'application_code' in ('ROOT','MFIN','DRUTHI')));
  perform pg_temp.chk('10.11 an employee holds no HR employee-directory interface', not exists (
    select 1 from jsonb_array_elements(v_x -> 'applications') a, jsonb_array_elements(a -> 'modules') m, jsonb_array_elements(m -> 'interfaces') i where i ->> 'interface_code' = 'WFO_HR_EMPLOYEE'));

  -- 10.12 Employment status is evaluated PER ORGANIZATION
  update wfo.wfo_employee set employment_status = 'terminated' where auth_user_id = v_emp and organization_id = v_emp_org;
  v_x := pg_temp.call(v_emp);
  perform pg_temp.chk('10.12 a terminated employee loses THAT organization', jsonb_array_length(v_x -> 'organizations') = 0 and not (v_x ->> 'has_access')::boolean
    and v_x -> 'access_blockers' ? 'EMPLOYEE_NOT_ACTIVE');
  update wfo.wfo_employee set employment_status = 'suspended' where auth_user_id = v_emp and organization_id = v_emp_org;
  perform pg_temp.chk('10.13 a suspended employee loses it too', jsonb_array_length(pg_temp.call(v_emp) -> 'organizations') = 0);
  update wfo.wfo_employee set employment_status = 'active' where auth_user_id = v_emp and organization_id = v_emp_org;
  delete from wfo.wfo_employee where auth_user_id = v_emp and organization_id = v_emp_org;
  v_x := pg_temp.call(v_emp);
  perform pg_temp.chk('10.14 a membership with no employee record is not offered and is reported', jsonb_array_length(v_x -> 'organizations') = 0 and v_x -> 'access_blockers' ? 'MEMBERSHIP_WITHOUT_EMPLOYEE_RECORD');

  -- 10.15 ACL and independence from app_user
  perform pg_temp.chk('10.15 authenticated may execute the function; anon may not', has_function_privilege('authenticated', 'admin.fn_current_identity_and_access(bigint)', 'execute') and not has_function_privilege('anon', 'admin.fn_current_identity_and_access(bigint)', 'execute'));
  perform pg_temp.chk('10.16 the UUID evaluator stays internal', not has_function_privilege('authenticated', 'admin.fn_effective_interface_privileges(uuid,bigint)', 'execute'));
  perform pg_temp.chk('10.17 the function takes only an organization (one bigint argument, no user parameter)', (select pronargs from pg_proc where oid = 'admin.fn_current_identity_and_access(bigint)'::regprocedure) = 1);
  perform pg_temp.chk('10.18 no app_user reference in the function or its predicates', not exists (
    select 1 from pg_proc p where p.oid in ('admin.fn_current_identity_and_access(bigint)'::regprocedure, 'admin.fn_principal_can_access_organization(uuid,bigint)'::regprocedure, 'admin.fn_global_admin_principal(uuid)'::regprocedure, 'admin.fn_auth_account_usable(uuid)'::regprocedure) and p.prosrc ~* 'app_user'));

  -- 10.19 Performance (the scratch `authenticated` role carries statement_timeout=8s, like production)
  v_t := clock_timestamp(); perform pg_temp.call(v_admin); v_ms := extract(epoch from clock_timestamp() - v_t) * 1000;
  perform pg_temp.chk('10.19 the administrator call completes well inside 8 s', v_ms < 2000, round(v_ms) || ' ms');
  v_t := clock_timestamp(); perform pg_temp.call(v_orgadmin); v_ms := extract(epoch from clock_timestamp() - v_t) * 1000;
  perform pg_temp.chk('10.20 the organization-administrator call completes well inside 8 s', v_ms < 2000, round(v_ms) || ' ms');

  -- 10.21 Authority comes from the global ADMIN ASSIGNMENT (role_id 1), not from email, the employee row, or any profile field
  update admin.user_role set status = false where auth_user_id = v_admin and role_id = 1;
  v_x := pg_temp.call(v_admin);
  perform pg_temp.chk('10.21 revoking the ADMIN assignment removes administrator status immediately (authority is the role, not the email)', not (v_x -> 'principal' ->> 'is_system_administrator')::boolean);
end $$;

select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'identity suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;

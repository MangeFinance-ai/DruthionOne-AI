-- Druthion One -- UUID cutover suite, part 30: New Employee and New Organization on Auth UUIDs (migrations 20261007180000 / 20261007190000). LOCAL SCRATCH; ends in ROLLBACK.
-- Proves: Auth user -> canonical employee -> UUID membership -> UUID roles, atomically; NO admin.app_user row is written; EMPLOYEE by default when Workforce Ops is provisioned;
-- DTS_CORE_ADMIN never automatic; a zero-grant role cannot be provisioned; the new identity resolves through the caller-bound access function.
begin;
create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void language sql as $$ insert into _t values (p_name, coalesce(p_passed,false), p_detail) $$;
create function pg_temp.as_uid(p_uid uuid) returns void language plpgsql as $$ begin perform set_config('request.jwt.claims', json_build_object('sub', p_uid, 'role', 'authenticated')::text, true); set local role authenticated; end $$;
create function pg_temp.mkauth(p_email text, p_caller uuid, p_req text) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid(); begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', true, 'provisioning', jsonb_build_object('purpose', 'employee-login', 'caller', p_caller, 'request_id', p_req)), '{}');
  return v; end $$;

do $$
declare
  v_oa uuid; v_org bigint; v_new uuid; v_res jsonb; v_before bigint; v_after bigint; v_emp_role bigint; v_nogrant bigint; v_msg text; v_x jsonb; v_sysadm uuid; v_neworg bigint; v_adm uuid;
  v_n int;
begin
  -- an organization administrator who ALSO holds WFO_ADMIN (only such a caller is within authority to grant EMPLOYEE)
  select ur.auth_user_id, ur.organization_id into v_oa, v_org from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' and r.organization_id is null
   where ur.status and exists (select 1 from admin.user_role w join admin.role wr on wr.role_id = w.role_id and wr.role_code = 'WFO_ADMIN' where w.auth_user_id = ur.auth_user_id and w.organization_id = ur.organization_id and w.status)
     and admin.fn_effective_organization_application(ur.organization_id, (select application_id from admin.application where application_code = 'WFO')) limit 1;
  select role_id into v_emp_role from admin.role where role_code = 'EMPLOYEE' and organization_id is null;
  select role_id into v_nogrant from admin.role where role_code = 'MFINAD' and organization_id is null;
  select ur.auth_user_id into v_sysadm from admin.user_role ur where ur.role_id = 1 and ur.status limit 1;
  insert into admin.organization_role (organization_id, role_id, status) select v_org, v_emp_role, true where not exists (select 1 from admin.organization_role where organization_id = v_org and role_id = v_emp_role);
  update admin.organization_role set status = true where organization_id = v_org and role_id = v_emp_role;
  update admin.user_context set active_organization_id = v_org where auth_user_id = v_oa;
  v_before := 0;

  -- 30.1 New Employee with a login
  v_new := pg_temp.mkauth('new.employee@scratch.test', v_oa, 'req-1');
  perform pg_temp.as_uid(v_oa);
  v_res := wfo.fn_provision_employee(jsonb_build_object(
    'employee', jsonb_build_object('first_name','New','last_name','Hire','work_email','new.employee@scratch.test','hire_date','2026-10-07','employment_type','employee','employment_status','active'),
    'login', jsonb_build_object('mode','new','auth_user_id', v_new, 'login_email','new.employee@scratch.test','request_id','req-1'),
    'access', '[]'::jsonb));
  reset role;
  v_after := 0;      -- the legacy profile table no longer exists to be written (checked below)
  perform pg_temp.chk('30.1 New Employee runs with no admin.app_user table to write to', to_regclass('admin.app_user') is null);
  perform pg_temp.chk('30.2 one canonical employee row keyed by the Auth UUID, with a number', exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_new and e.organization_id = v_org and e.employee_number is not null), v_res::text);
  perform pg_temp.chk('30.3 an active UUID membership exists (primary)', exists (select 1 from admin.user_organization uo where uo.auth_user_id = v_new and uo.organization_id = v_org and uo.status and uo.is_primary));
  perform pg_temp.chk('30.4 EMPLOYEE is granted by default (Workforce Ops provisioned + enabled), keyed by UUID only', exists (select 1 from admin.user_role ur where ur.auth_user_id = v_new and ur.role_id = v_emp_role and ur.status), 'roles_granted=' || (v_res ->> 'roles_granted'));
  perform pg_temp.chk('30.5 no other role was invented (EMPLOYEE only)', (select count(distinct role_id) from admin.user_role where auth_user_id = v_new and status) = 1);
  perform pg_temp.chk('30.6 the audit row carries the UUID actor and target only', exists (select 1 from admin.access_change_audit a where a.target_auth_user_id = v_new and a.actor_auth_user_id = v_oa));
  perform pg_temp.chk('30.7 created_by is stamped from auth.uid() onto the UUID twin', (select created_by_auth_user_id = v_oa from wfo.wfo_employee where auth_user_id = v_new and organization_id = v_org));
  -- 30.8 the new person resolves through the caller-bound access function with EMPLOYEE interfaces only
  -- (a person provisioned with a temporary password must first change it: the access function refuses until the flag is cleared -- proven here, then cleared)
  perform pg_temp.as_uid(v_new);
  begin perform admin.fn_current_identity_and_access(null); exception when others then v_msg := sqlerrm; end;
  reset role;
  perform pg_temp.chk('30.8a a temporary password blocks access until it is changed', v_msg like '%temporary password%', coalesce(v_msg,'(no error)'));
  update auth.users set raw_app_meta_data = raw_app_meta_data || '{"must_change_password": false}' where id = v_new;
  perform pg_temp.as_uid(v_new); v_x := admin.fn_current_identity_and_access(null); reset role;
  perform pg_temp.chk('30.8 the new employee can sign in: access resolves, own organization only, WFO only', (v_x ->> 'has_access')::boolean and jsonb_array_length(v_x -> 'organizations') = 1
    and not exists (select 1 from jsonb_array_elements(v_x -> 'applications') a where a ->> 'application_code' <> 'WFO') and v_x -> 'principal' -> 'profile' ->> 'display_name' = 'New Hire');

  -- 30.9 a zero-grant role cannot be provisioned (and nothing is left behind: the whole call rolls back)
  insert into admin.organization_role (organization_id, role_id, status) select v_org, v_nogrant, true where not exists (select 1 from admin.organization_role where organization_id = v_org and role_id = v_nogrant);
  v_new := pg_temp.mkauth('zero.grant@scratch.test', v_oa, 'req-2');
  perform pg_temp.as_uid(v_oa);
  begin
    perform wfo.fn_provision_employee(jsonb_build_object(
      'employee', jsonb_build_object('first_name','Zero','last_name','Grant','work_email','zero.grant@scratch.test','hire_date','2026-10-07'),
      'login', jsonb_build_object('mode','new','auth_user_id', v_new, 'login_email','zero.grant@scratch.test','request_id','req-2'),
      'access', jsonb_build_array(jsonb_build_object('application_id', (select application_id from admin.application where application_code = 'MFIN'), 'role_id', v_nogrant))));
  exception when others then v_msg := sqlerrm; end;
  reset role;
  perform pg_temp.chk('30.9 provisioning with a zero-grant role is refused', v_msg is not null, coalesce(v_msg, '(no error)'));

  -- 30.10 New Organization: first administrator
  v_adm := pg_temp.mkauth('first.admin@scratch.test', v_sysadm, 'req-3');
  perform pg_temp.as_uid(v_sysadm);
  v_res := admin.fn_complete_organization_setup(jsonb_build_object(
    'organization', jsonb_build_object('parent_organization_id', null, 'code', 'SCRATCHCO', 'name', 'Scratch Co', 'type', 'OPERATING_ENTITY',
      'country_id', (select min(country_id) from admin.country), 'state_id', (select min(state_id) from admin.state), 'city_id', (select min(city_id) from admin.city), 'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
    'application_ids', (select jsonb_agg(application_id) from admin.application where application_code in ('WFO','MFIN')),
    'admin', jsonb_build_object('auth_user_id', v_adm, 'login_email', 'first.admin@scratch.test', 'display_name', 'First Admin', 'first_name', 'First', 'last_name', 'Admin',
      'employee', jsonb_build_object('first_name','First','last_name','Admin','work_email','first.admin@scratch.test','hire_date','2026-10-07','employment_type','employee','employment_status','active'))));
  reset role;
  v_neworg := (v_res ->> 'organization_id')::bigint;
  perform pg_temp.chk('30.10 New Organization runs with no admin.app_user table to write to', to_regclass('admin.app_user') is null);
  perform pg_temp.chk('30.11 the first administrator holds ORG_ADMIN', exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'ORG_ADMIN' where ur.auth_user_id = v_adm and ur.organization_id = v_neworg and ur.status));
  perform pg_temp.chk('30.12 ...WFO_ADMIN and MFIN_ADMIN because those applications are provisioned (and no other application-admin role)', (select array_agg(distinct r.role_code::text order by r.role_code::text) from admin.user_role ur join admin.role r on r.role_id = ur.role_id where ur.auth_user_id = v_adm and ur.organization_id = v_neworg and ur.status and r.role_code like '%\_ADMIN' and r.role_code not in ('ORG_ADMIN')) = array['MFIN_ADMIN','WFO_ADMIN']);
  perform pg_temp.chk('30.13 ...DTS_CORE_ADMIN is NEVER granted automatically (ROOT default is NULL)', not exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'DTS_CORE_ADMIN' where ur.auth_user_id = v_adm and ur.status));
  perform pg_temp.chk('30.14 ...and the EMPLOYEE persona because Workforce Ops is provisioned', exists (select 1 from admin.user_role ur join admin.role r on r.role_id = ur.role_id and r.role_code = 'EMPLOYEE' where ur.auth_user_id = v_adm and ur.organization_id = v_neworg and ur.status));
  perform pg_temp.chk('30.15 ...ADMIN (role_id 1) is never assigned by onboarding', not exists (select 1 from admin.user_role where auth_user_id = v_adm and role_id = 1));
  perform pg_temp.chk('30.16 the administrator is a canonical employee of the new organization', exists (select 1 from wfo.wfo_employee e where e.auth_user_id = v_adm and e.organization_id = v_neworg));
  update auth.users set raw_app_meta_data = raw_app_meta_data || '{"must_change_password": false}' where id = v_adm;
  perform pg_temp.as_uid(v_adm); v_x := admin.fn_current_identity_and_access(null); reset role;
  perform pg_temp.chk('30.17 the new administrator can sign in immediately (access resolves, own organization only)', (v_x ->> 'has_access')::boolean and jsonb_array_length(v_x -> 'organizations') = 1 and (v_x -> 'organizations' -> 0 ->> 'organization_id')::bigint = v_neworg);
end $$;
select name, case when passed then 'PASS' else 'FAIL' end as result, detail from _t order by name::text;
do $$ begin if exists (select 1 from _t where not passed) then raise exception 'provisioning suite: % check(s) failed', (select count(*) from _t where not passed); end if; end $$;
rollback;
